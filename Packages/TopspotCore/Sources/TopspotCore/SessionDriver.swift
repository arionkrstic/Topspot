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

/// Delivers a single callback at a monotonic time. Later requests may supersede earlier ones,
/// and should (P2.2): the machine's latest request is always its earliest pending deadline, so
/// a scheduler that keeps only the latest timer never fires for a deadline already met. The
/// callback must not run before `time` on the clock the driver was given.
public protocol WakeScheduler: AnyObject {
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void)
}

/// Runs a client session against real adapters: encodes control messages, decodes incoming
/// ones, schedules wakes and reports status changes. Single-threaded: call it from one
/// serial queue.
///
/// Every event, demand reading and sample goes through a `TransportCoordinator` (D13, D16),
/// so the Auto policy hears the same session the machine runs. Events produce exactly the
/// machine's effects; a demand reading or sample may add a proposal or a BLE control ping
/// over BLE control, never anything else. The coordinator needs a random source for
/// promotion-backoff jitter: pass `random:` (tests use a fixed source); with
/// `SystemRandomSource` the shorter initializer supplies one.
public final class SessionDriver<Random: RandomSource> {
    public private(set) var coordinator: TransportCoordinator<Random>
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
        self.coordinator = coordinator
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

    public var machine: SessionMachine<Random> { coordinator.machine }

    public var status: SessionStatus { machine.status }

    /// What the policy said about the latest demand sample, forwarded or not.
    public var lastRecommendation: PolicyRecommendation { recommendation }

    /// How long the adapter may wait before its next `record(_:)` (P2.2); ask after each one.
    public var recommendedSampleInterval: TimeInterval { coordinator.recommendedSampleInterval(now: clock()) }

    public func post(_ event: SessionEvent) {
        traceBeforeHandling(event)
        let losses = machine.heartbeatLosses
        let setupTimeouts = machine.dataSetupTimeouts
        let authenticationTimeouts = machine.authenticationTimeouts
        let proposalTimeouts = machine.proposalTimeouts
        let effects = handle(event, now: clock())
        // D1.6: traced before the effects run, so the Mac can still see the link it gave up on.
        if machine.authenticationTimeouts != authenticationTimeouts { onTrace?(.controlTimeout(.authentication)) }
        if machine.proposalTimeouts != proposalTimeouts { onTrace?(.controlTimeout(.proposalAnswer)) }
        perform(effects)
        if machine.dataSetupTimeouts != setupTimeouts, let kind = machine.lastDataSetupTimeout {
            onTrace?(.dataLinkFailed(kind))  // D1.5: the path missed its setup deadline
        }
        if machine.heartbeatLosses != losses, let interval = machine.configuration.recovery.heartbeat?.seconds {
            onTrace?(.heartbeat(interval: interval))
        }
        publishStatus()
    }

    /// Takes one reading of the Mac's data-plane counters, with `time` from this driver's
    /// clock. Gateway demand reports and BLE control round trips received since are merged in
    /// (D16). When a sample is due it goes to the Auto policy; a promotion or demotion goes out
    /// as a proposal over BLE control, and a BLE control ping may follow. Returns the
    /// measurement when a sample was due.
    @discardableResult
    public func record(_ reading: DemandReading, bluetoothDataHealthy: Bool = true) -> DemandMeasurement? {
        let step = coordinator.record(reading, bluetoothDataHealthy: bluetoothDataHealthy)
        if step.measurement != nil { recommendation = coordinator.lastRecommendation }
        perform(step.effects)
        publishStatus()
        return step.measurement
    }

    /// Forgets the demand baseline and any gateway report, for example when sampling stops.
    public func resetDemand() {
        coordinator.resetDemand()
    }

    /// Feeds one demand sample measured elsewhere to the Auto policy. A promotion or demotion
    /// it allows goes out as a proposal over BLE control; nothing opens until the gateway
    /// accepts. Prefer `record(_:)`, which also merges the gateway's view.
    @discardableResult
    public func observe(_ sample: DemandSample, bluetoothDataHealthy: Bool = true) -> PolicyRecommendation {
        let effects = coordinator.observe(sample, bluetoothDataHealthy: bluetoothDataHealthy)
        recommendation = coordinator.lastRecommendation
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

    /// The coordinator's state is updated before any effect runs, so an adapter that posts
    /// from inside an effect sees the current session.
    private func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        coordinator.handle(event, now: now)
    }

    private func perform(_ effects: [SessionEffect]) {
        for (index, effect) in effects.enumerated() {
            switch effect {
            case .connectControl(let peer):
                control.connectControl(to: peer)
            case .authenticate(let peer):
                control.authenticate(peer)
            case .send(let message):
                guard let bytes = try? ControlCodec.encode(message), control.sendControl(bytes) else {
                    // A control message that cannot be sent leaves the peer out of step: treat as loss.
                    // The wake this event requested is still scheduled: the machine counts on it (P2.2).
                    for case .wake(let time) in effects[(index + 1)...] { schedule(time) }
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
                schedule(time)
            }
        }
    }

    private func schedule(_ time: TimeInterval) {
        scheduler.schedule(at: time) { [weak self] in self?.post(.tick) }
    }

    private func traceBeforeHandling(_ event: SessionEvent) {
        guard let onTrace else { return }
        switch event {
        case .userConnect(let peer):
            // A session starts: record which recovery switches it runs with (W2.3).
            if machine.pairedPeers.contains(peer), machine.target != peer {
                onTrace(.recovery(machine.configuration.recovery))
            }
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

public extension SessionDriver where Random == SystemRandomSource {
    /// Coordinated with the default policy and the system random source.
    convenience init(machine: SessionMachine<SystemRandomSource>, control: ControlLinkAdapter, data: DataPathAdapter,
                     scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        self.init(machine: machine, policy: TransportPolicy(), random: SystemRandomSource(),
                  control: control, data: data, scheduler: scheduler, clock: clock)
    }
}
