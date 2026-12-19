import Foundation

/// Runs the iPhone gateway's `GatewayMachine` for the app, as `SessionDriver` runs the Mac's
/// session: it hands each event to the machine, passes the effects to the app, schedules the
/// machine's wake and turns it back into a `tick`, reports the deadline traces and status
/// changes, and takes the gateway's demand readings (D16). Single-threaded: call it from one
/// serial queue (the app's main queue). Logic only; the app performs every effect.
///
/// Run to completion (R7, docs/GATEWAY-DRIVER.md): an event is handled, its effects passed to
/// `onEffects`, its wake scheduled, its status reported and its `then` run, before the next one
/// is looked at. An event posted while the driver is busy (from inside `onEffects`, `onTrace`,
/// `onStatus`, a `then`, or a wake that fires at once) is queued and handled after the current
/// pass, first in first out. So no effect computed for an older state runs after a newer event,
/// nothing posted is lost or reordered, and the last wake requested is always the machine's
/// latest (P2.2, D26). A caller that posts from inside a callback must not expect the event to
/// be handled when `post` returns; it passes `then` for work that needs the state the event
/// leaves. With nothing posted from inside a callback, the driver does exactly what the app's
/// `apply(gateway.handle(event, now: now))` did: the same effects in the same order, the same
/// wake, and the same deadline traces.
public final class GatewayDriver {
    /// The gateway's state. Read it freely, also from inside a callback, where it is the state
    /// the event being reported left.
    public private(set) var machine: GatewayMachine
    /// One call for every handled event (a pass), with the machine's effects for it in order and
    /// the `.wake` left out: the driver schedules it, after this call returns. Called for every
    /// pass, also with no effects, so the app can refresh what it shows after each event, as its
    /// `apply` did. Events posted from here are queued (R7).
    public var onEffects: (([GatewayEffect]) -> Void)?
    /// Typed, redaction-safe trace events: the traces passed with `post(_:tracing:then:)`, just
    /// before their event is handled, then the deadline traces the event caused, before its
    /// effects (D1.5 `dataLinkFailed` for an armed path that never bound, D1.6
    /// `controlTimeout(.authentication)` for a control link that never authenticated).
    public var onTrace: ((TraceEvent) -> Void)?
    /// The machine's status, after a pass that changed it (not for the initial status).
    public var onStatus: ((GatewaySessionStatus) -> Void)?
    /// True from the start of one pass until the work it left behind is done. Posts made while
    /// it is true are queued.
    public private(set) var isHandling = false

    private let scheduler: WakeScheduler
    private let clock: () -> TimeInterval
    private var lastStatus: GatewaySessionStatus
    /// R7: work posted while `isHandling`, handled in order once the current pass completes.
    private var queued: [Work] = []

    /// One event, as it was posted.
    private struct Work {
        let event: GatewayEvent
        let traces: [TraceEvent]
        let then: (() -> Void)?
    }

    /// - Parameters:
    ///   - scheduler: delivers the machine's wake; a later request should supersede an earlier
    ///     one (P2.2), as the apps' `WakeTimer` does. When it fires, the driver posts `.tick`.
    ///   - clock: the monotonic clock the machine's times are on.
    public init(machine: GatewayMachine, scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        self.machine = machine
        self.scheduler = scheduler
        self.clock = clock
        lastStatus = machine.status
    }

    public var status: GatewaySessionStatus { machine.status }

    /// Handles one event: `traces` go to `onTrace` first, then the machine handles the event at
    /// the clock's time, its effects go to `onEffects`, its wake is scheduled, its status
    /// reported, and `then` runs, seeing the state this event left. While the driver is busy the
    /// whole of that is queued and runs after the current work, in order (R7).
    public func post(_ event: GatewayEvent, tracing traces: [TraceEvent] = [], then: (() -> Void)? = nil) {
        queued.append(Work(event: event, traces: traces, then: then))
        guard !isHandling else { return }
        isHandling = true
        // Nothing here throws, so `isHandling` is always cleared.
        while !queued.isEmpty { handle(queued.removeFirst()) }
        isHandling = false
    }

    /// Takes one reading of the gateway's demand for the current client (D16, D18), as the app's
    /// sampler did: only while the gateway runs and has a client; `bytesFromInternet` is the
    /// SOCKS server's cumulative received count (a negative value reads as 0), and
    /// `bluetoothQueue` (the BLE outbox and sealed backlog, and the oldest queued byte's age) is
    /// asked for only while BLE is the active link, because peer Wi-Fi and USB socket buffers
    /// are not visible. The reading is stamped now and posted like any event; the machine sends
    /// a report only to an authenticated client that advertised the feature. Returns false, and
    /// does nothing, when there is no client, so the app updates its Live Activity itself.
    @discardableResult
    public func sampleDemand(bytesFromInternet: Int64,
                             bluetoothQueue: () -> (bytes: Int, oldestAge: TimeInterval)) -> Bool {
        guard machine.running, machine.client != nil else { return false }
        var queue: (bytes: Int, oldestAge: TimeInterval) = (bytes: 0, oldestAge: 0)
        if machine.active == .bluetooth { queue = bluetoothQueue() }
        let reading = GatewayDemandReading(time: clock(), bytesFromInternet: UInt64(max(0, bytesFromInternet)),
                                           queuedBytes: queue.bytes, oldestQueuedAge: queue.oldestAge)
        post(.demandSampled(reading))
        return true
    }

    /// How long the app's sampler may wait before its next reading: `unattended` with no client
    /// (no byte can move and no report can go out, P2.5), otherwise the machine's
    /// `recommendedSampleInterval` (P2.2).
    public func sampleInterval(unattended: TimeInterval) -> TimeInterval {
        machine.client == nil ? unattended : machine.recommendedSampleInterval
    }

    /// The gateway's state in the client's `SessionStatus` vocabulary, the only status
    /// `TraceEvent` holds, so `TraceAnalysis` reads both ends' traces the same way: waiting →
    /// connectingControl, verifying → authenticating, connected without data → controlConnected
    /// or establishingData(armed), serving → online(link) or offline(noCellular), holding a
    /// session without control → controlRecovering(data still flowing, attempt 0; the Mac
    /// makes the attempts).
    public static func traceStatus(of machine: GatewayMachine, cellular: Bool) -> SessionStatus {
        switch machine.status {
        case .stopped: return .stopped
        case .waitingForClient: return .connectingControl
        case .authenticating: return .authenticating
        case .clientConnected: return machine.armed.map { .establishingData($0) } ?? .controlConnected
        case .serving(_, let kind): return cellular ? .online(kind) : .offline(.noCellular)
        case .controlRecovering: return .controlRecovering(dataStillFlowing: machine.active, attempt: 0)
        }
    }

    // MARK: - Private

    /// One pass: the event's traces, the event, its deadline traces, its effects, its wake, its
    /// status and its `then`, with nothing else in between.
    private func handle(_ work: Work) {
        for trace in work.traces { onTrace?(trace) }
        let missed = machine.dataSetupTimeouts
        let unauthenticated = machine.authenticationTimeouts
        let now = clock()
        var effects = machine.handle(work.event, now: now)
        // Traced before the effects run, as the app's tick did.
        if machine.dataSetupTimeouts != missed, let kind = machine.lastDataSetupTimeout {
            onTrace?(.dataLinkFailed(kind))  // D1.5: armed but never bound
        }
        if machine.authenticationTimeouts != unauthenticated {
            onTrace?(.controlTimeout(.authentication))  // D1.6: connected, never authenticated
        }
        var wake: TimeInterval?
        effects.removeAll { effect in
            guard case .wake(let time) = effect else { return false }
            wake = time
            return true
        }
        onEffects?(effects)
        // After this pass's effects and before anything they posted: the last wake requested is
        // the machine's latest (P2.2).
        if let wake { scheduler.schedule(at: wake) { [weak self] in self?.post(.tick) } }
        publishStatus()
        work.then?()
    }

    private func publishStatus() {
        let current = machine.status
        guard current != lastStatus else { return }
        lastStatus = current
        onStatus?(current)
    }
}
