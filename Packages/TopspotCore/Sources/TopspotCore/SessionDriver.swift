import Foundation

/// Carries BLE control bytes for the driver. Implemented by the CoreBluetooth adapter
/// (through the authenticated session layer once S1 lands).
public protocol ControlLinkAdapter: AnyObject {
    func connectControl(to peer: PeerID)
    func authenticate(_ peer: PeerID)
    func disconnectControl()
    /// Returns false when the link refuses more bytes (backpressure or not connected).
    func sendControl(_ bytes: Data) -> Bool
}

/// Opens and closes data paths. Opening is only ever requested after agreement.
public protocol DataPathAdapter: AnyObject {
    func openData(_ kind: TransportKind)
    func closeData(_ kind: TransportKind)
}

/// Delivers a single callback at a monotonic time. Later requests may supersede earlier ones.
public protocol WakeScheduler: AnyObject {
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void)
}

/// Runs a client session against real adapters: encodes control messages, decodes incoming
/// ones, schedules wakes and reports status changes. Single-threaded: call it from one
/// serial queue.
///
/// Events and demand samples go through a `TransportCoordinator` (D13), so the Auto policy
/// hears the same session the machine runs. Events produce exactly the machine's effects;
/// a demand sample may add a proposal over BLE control, never anything else.
///
/// The coordinator needs a random source for promotion-backoff jitter. The original
/// `init(machine:control:data:scheduler:clock:)` still works: with `SystemRandomSource` it
/// coordinates; with any other source it has none to give the policy, so it runs the machine
/// alone and `observe(_:)` moves nothing. Pass `random:` to coordinate with a test source.
public final class SessionDriver<Random: RandomSource> {
    private enum Core {
        case machineOnly(SessionMachine<Random>)
        case coordinated(TransportCoordinator<Random>)
    }

    private var core: Core
    public var onStatus: ((SessionStatus) -> Void)?
    /// Typed, redaction-safe trace events (T1): proposals sent, decisions on them, data links
    /// reported ready or failed, Bluetooth and cellular changes. Status goes to `onStatus`.
    public var onTrace: ((TraceEvent) -> Void)?
    private let control: ControlLinkAdapter
    private let data: DataPathAdapter
    private let scheduler: WakeScheduler
    private let clock: () -> TimeInterval
    private var lastStatus: SessionStatus?
    private var recommendation: PolicyRecommendation = .stay

    public init(coordinator: TransportCoordinator<Random>, control: ControlLinkAdapter, data: DataPathAdapter,
                scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        self.core = .coordinated(coordinator)
        self.control = control
        self.data = data
        self.scheduler = scheduler
        self.clock = clock
    }

    /// - Parameter random: jitter for the policy's promotion backoff.
    public convenience init(machine: SessionMachine<Random>, policy: TransportPolicy = TransportPolicy(),
                            random: Random, control: ControlLinkAdapter, data: DataPathAdapter,
                            scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        self.init(coordinator: TransportCoordinator(machine: machine, policy: policy, random: random),
                  control: control, data: data, scheduler: scheduler, clock: clock)
    }

    /// Coordinated with the default policy when `Random` is `SystemRandomSource`; otherwise
    /// the machine runs alone (see the type's documentation).
    public init(machine: SessionMachine<Random>, control: ControlLinkAdapter, data: DataPathAdapter,
                scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        if let random = SystemRandomSource() as? Random {
            self.core = .coordinated(TransportCoordinator(machine: machine, random: random))
        } else {
            self.core = .machineOnly(machine)
        }
        self.control = control
        self.data = data
        self.scheduler = scheduler
        self.clock = clock
    }

    public var machine: SessionMachine<Random> {
        switch core {
        case .machineOnly(let machine): return machine
        case .coordinated(let coordinator): return coordinator.machine
        }
    }

    /// Nil when the driver runs the machine alone.
    public var coordinator: TransportCoordinator<Random>? {
        if case .coordinated(let coordinator) = core { return coordinator }
        return nil
    }

    public var status: SessionStatus { machine.status }

    /// What the policy said about the latest demand sample, forwarded or not.
    public var lastRecommendation: PolicyRecommendation { recommendation }

    public func post(_ event: SessionEvent) {
        traceBeforeHandling(event)
        perform(handle(event, now: clock()))
        publishStatus()
    }

    /// Feeds one demand sample to the Auto policy. A promotion or demotion it allows goes out
    /// as a proposal over BLE control; nothing opens until the gateway accepts.
    @discardableResult
    public func observe(_ sample: DemandSample, bluetoothDataHealthy: Bool = true) -> PolicyRecommendation {
        guard case .coordinated(var coordinator) = core else { return .stay }
        let effects = coordinator.observe(sample, bluetoothDataHealthy: bluetoothDataHealthy)
        recommendation = coordinator.lastRecommendation
        core = .coordinated(coordinator)
        perform(effects)
        publishStatus()
        return recommendation
    }

    /// Bytes from the control channel. Malformed or unsupported input ends the control
    /// link rather than being guessed at.
    public func receiveControl(_ bytes: Data) {
        do {
            post(.received(try ControlCodec.decode(bytes)))
        } catch {
            control.disconnectControl()
            post(.controlLost)
        }
    }

    // MARK: - Private

    /// The core's state is written back before any effect runs, so an adapter that posts
    /// from inside an effect sees the current session.
    private func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        switch core {
        case .machineOnly(var machine):
            let effects = machine.handle(event, now: now)
            core = .machineOnly(machine)
            return effects
        case .coordinated(var coordinator):
            let effects = coordinator.handle(event, now: now)
            core = .coordinated(coordinator)
            return effects
        }
    }

    private func perform(_ effects: [SessionEffect]) {
        for effect in effects {
            switch effect {
            case .connectControl(let peer):
                control.connectControl(to: peer)
            case .authenticate(let peer):
                control.authenticate(peer)
            case .send(let message):
                guard let bytes = try? ControlCodec.encode(message), control.sendControl(bytes) else {
                    // A control message that cannot be sent leaves the peer out of step: treat as loss.
                    control.disconnectControl()
                    perform(handle(.controlLost, now: clock()))
                    return
                }
                if case .proposeMode(let proposal) = message {
                    onTrace?(.proposal(proposal.mode, proposal.transport))
                }
            case .openData(let kind):
                data.openData(kind)
            case .closeData(let kind):
                data.closeData(kind)
            case .disconnectControl:
                control.disconnectControl()
            case .wake(let time):
                scheduler.schedule(at: time) { [weak self] in self?.post(.tick) }
            }
        }
    }

    private func traceBeforeHandling(_ event: SessionEvent) {
        guard let onTrace else { return }
        switch event {
        case .bluetoothChanged(let availability):
            onTrace(.bluetooth(availability))
        case .received(.modeDecision(let decision)):
            // Only an answer to the proposal in flight is a decision; stale ones are ignored.
            if machine.pendingProposal?.id == decision.proposalID {
                onTrace(.decision(accepted: decision.accepted))
            }
        case .received(.gatewayStatus(let gateway)):
            onTrace(.cellular(gateway.cellularAvailable))
        case .dataReady(let kind):
            onTrace(.dataLinkReady(kind))
        case .dataFailed(let kind):
            onTrace(.dataLinkFailed(kind))
        default:
            break
        }
    }

    private func publishStatus() {
        let current = machine.status
        guard current != lastStatus else { return }
        lastStatus = current
        onStatus?(current)
    }
}
