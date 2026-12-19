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
/// Run to completion (R7): an event is handled, its effects performed, its traces and status
/// reported, before the next one is looked at. An event, control bytes, a reading or a sample
/// that arrives while the driver is busy (an adapter or callback posting from inside an effect,
/// a trace or a status) is queued and handled after everything already computed has run, in
/// arrival order. So no effect computed for an older state runs after a newer event, and the
/// last wake requested is always the machine's latest (P2.2, D26). The only exception is the
/// driver's own: a control message the link refuses is control loss at once (the rest of that
/// pass is dropped but for its closes and its wake), as before. A caller that posts from inside
/// a callback must not expect the event to be handled when `post` returns.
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
    /// What the policy said about the latest demand sample, forwarded or not.
    public private(set) var lastRecommendation: PolicyRecommendation = .stay
    /// R7: work that arrived while `busy`, handled in order once the current work completes.
    private var queued: [Work] = []
    /// True from the start of one unit of work until the queue it left behind is empty.
    private var busy = false

    /// One unit of work, as it was handed to the driver.
    private enum Work {
        case event(SessionEvent)
        case controlBytes(Data)
        case reading(DemandReading, bluetoothDataHealthy: Bool)
        case sample(DemandSample, bluetoothDataHealthy: Bool)
    }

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

    /// How long the adapter may wait before its next `record(_:)` (P2.2); ask after each one.
    public var recommendedSampleInterval: TimeInterval { coordinator.recommendedSampleInterval(now: clock()) }

    /// Handles one event and performs its effects. While the driver is busy (called from inside
    /// an effect, a trace or a status callback), the event is queued instead and handled after
    /// the current work completes (R7).
    public func post(_ event: SessionEvent) {
        guard !busy else { return queued.append(.event(event)) }
        runToCompletion { handle(event) }
    }

    /// Takes one reading of the Mac's data-plane counters, with `time` from this driver's
    /// clock. Gateway demand reports and BLE control round trips received since are merged in
    /// (D16). When a sample is due it goes to the Auto policy; a promotion or demotion goes out
    /// as a proposal over BLE control, and a BLE control ping may follow. Returns the
    /// measurement when a sample was due. Called while the driver is busy, the reading is
    /// queued like an event (R7) and this returns nil.
    @discardableResult
    public func record(_ reading: DemandReading, bluetoothDataHealthy: Bool = true) -> DemandMeasurement? {
        guard !busy else {
            queued.append(.reading(reading, bluetoothDataHealthy: bluetoothDataHealthy))
            return nil
        }
        return runToCompletion { recordNow(reading, bluetoothDataHealthy: bluetoothDataHealthy) }
    }

    /// Forgets the demand baseline and any gateway report, for example when sampling stops.
    public func resetDemand() { coordinator.resetDemand() }

    /// Feeds one demand sample measured elsewhere to the Auto policy. A promotion or demotion
    /// it allows goes out as a proposal over BLE control; nothing opens until the gateway
    /// accepts. Prefer `record(_:)`, which also merges the gateway's view. Called while the
    /// driver is busy, the sample is queued like an event (R7) and this returns the previous
    /// recommendation.
    @discardableResult
    public func observe(_ sample: DemandSample, bluetoothDataHealthy: Bool = true) -> PolicyRecommendation {
        guard !busy else {
            queued.append(.sample(sample, bluetoothDataHealthy: bluetoothDataHealthy))
            return lastRecommendation
        }
        return runToCompletion { observeNow(sample, bluetoothDataHealthy: bluetoothDataHealthy) }
    }

    /// Bytes from the control channel. Malformed or unsupported input ends the control
    /// link rather than being guessed at. Queued like an event while the driver is busy (R7).
    public func receiveControl(_ bytes: Data) {
        guard !busy else { return queued.append(.controlBytes(bytes)) }
        runToCompletion { handleControlBytes(bytes) }
    }

    // MARK: - Private

    /// R7: runs `body` as the current unit of work, then everything queued while it ran (and
    /// while the queued work ran), first in first out. Nothing here throws, so `busy` is always
    /// cleared.
    private func runToCompletion<Value>(_ body: () -> Value) -> Value {
        busy = true
        let result = body()
        while !queued.isEmpty {
            switch queued.removeFirst() {
            case .event(let event): handle(event)
            case .controlBytes(let bytes): handleControlBytes(bytes)
            case .reading(let reading, let healthy): _ = recordNow(reading, bluetoothDataHealthy: healthy)
            case .sample(let sample, let healthy): _ = observeNow(sample, bluetoothDataHealthy: healthy)
            }
        }
        busy = false
        return result
    }

    /// One event, its effects, its traces and the status it leaves, with nothing in between.
    private func handle(_ event: SessionEvent) {
        traceBeforeHandling(event)
        let before = (losses: machine.heartbeatLosses, setup: machine.dataSetupTimeouts, connect: machine.connectTimeouts,
                      authentication: machine.authenticationTimeouts, proposal: machine.proposalTimeouts)
        let effects = coordinator.handle(event, now: clock())
        // D1.6: traced before the effects run, so the Mac can still see the link it gave up on.
        if machine.connectTimeouts != before.connect { onTrace?(.controlTimeout(.connect)) }
        if machine.authenticationTimeouts != before.authentication { onTrace?(.controlTimeout(.authentication)) }
        if machine.proposalTimeouts != before.proposal { onTrace?(.controlTimeout(.proposalAnswer)) }
        perform(effects)
        if machine.dataSetupTimeouts != before.setup, let kind = machine.lastDataSetupTimeout {
            onTrace?(.dataLinkFailed(kind))  // D1.5: the path missed its setup deadline
        }
        if machine.heartbeatLosses != before.losses, let interval = machine.configuration.recovery.heartbeat?.seconds {
            onTrace?(.heartbeat(interval: interval))
        }
        publishStatus()
    }

    private func handleControlBytes(_ bytes: Data) {
        do {
            handle(.received(try ControlCodec.decode(bytes)))
        } catch {
            control.disconnectControl()
            handle(.controlLost)
        }
    }

    private func recordNow(_ reading: DemandReading, bluetoothDataHealthy: Bool) -> DemandMeasurement? {
        let step = coordinator.record(reading, bluetoothDataHealthy: bluetoothDataHealthy)
        if step.measurement != nil { lastRecommendation = coordinator.lastRecommendation }
        perform(step.effects)
        publishStatus()
        return step.measurement
    }

    private func observeNow(_ sample: DemandSample, bluetoothDataHealthy: Bool) -> PolicyRecommendation {
        let effects = coordinator.observe(sample, bluetoothDataHealthy: bluetoothDataHealthy)
        lastRecommendation = coordinator.lastRecommendation
        perform(effects)
        publishStatus()
        return lastRecommendation
    }

    /// Effects run after the coordinator's state is updated and, by `runToCompletion`, before any
    /// newer event is handled (R7): an adapter that posts from inside an effect has its event
    /// queued, and the rest of this list still runs against the state it was computed for.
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
                    // The driver's own loss is handled here, ahead of anything queued (R7): the rest
                    // of this pass is dropped, so no effect computed before the loss runs after it,
                    // except its closes. The machine has already forgotten those paths, and the loss
                    // below cannot close them again: skipped, a path stayed open in the app with no
                    // owner (Disconnect whose goodbye was refused; a path a mode change retired,
                    // which then kept carrying data after re-authentication). Closing is always safe.
                    for later in effects[(index + 1)...] {
                        switch later {
                        case .wake(let time): schedule(time)
                        case .closeData(let kind): data.closeData(kind)
                        default: break
                        }
                    }
                    control.disconnectControl()
                    perform(coordinator.handle(.controlLost, now: clock()))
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
