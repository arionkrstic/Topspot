import Foundation

/// T1 instrumentation: a bounded, privacy-preserving timeline of session events with
/// monotonic timestamps. Events are typed so nothing free-form can be logged: no
/// destinations, addresses, device identifiers, keys or payload bytes. Nothing leaves
/// the device unless the user exports it.
public enum TraceEvent: Equatable, Sendable {
    case lifecycle(String)                       // a fixed lifecycle name, e.g. "background"
    case bluetooth(BluetoothAvailability)
    case status(SessionStatus)
    case proposal(DataMode, TransportKind)
    case decision(accepted: Bool)
    case dataLinkReady(TransportKind)
    case dataLinkFailed(TransportKind)
    case pathObserved(ObservedPath, for: TransportKind)
    case resume(streams: Int)
    case queue(bytes: Int, oldestAge: TimeInterval)
    case cellular(Bool)
    case controlRecovered(after: TimeInterval)
    /// The W2.3 control heartbeat at this interval declared BLE control lost (docs/RECOVERY.md).
    case heartbeat(interval: TimeInterval)
    /// D1.6: a control-plane deadline was missed: a connected control link did not authenticate
    /// in time, or a proposal went unanswered.
    case controlTimeout(ControlTimeout)
    /// W2.3: the recovery switches this session runs with, as their fixed label ("control",
    /// "hb15", "listener", ...), recorded at session start. Never free text.
    case recovery(RecoverySettings)
    /// T1.4: a data link's path check passed: the path it was accepted on, by class only
    /// (`peerToPeer`, `usb`, ...), never an interface name or address. The refusal is
    /// `pathObserved`.
    case pathAccepted(ObservedPath, for: TransportKind)
    /// T1.4: how this BLE link's credit grants travel, recorded when `negotiateCredit(sealed:)`
    /// fixes it (and, if wanted, as `awaiting` when the link starts).
    case creditMode(BLECreditMode)
    /// T1.4: cumulative BLE flow counters, numbers only. Recorded as two entries at the same
    /// time: `bleFlow` (data bytes, queue, stalls) and `bleGrants` (grants and control bytes).
    /// The caller decides how often, normally through `BLEFlowTraceGate`.
    case bleFlow(BLEFlowSample)

    /// Lifecycle names allowed in a trace. Anything else is recorded as "other".
    /// `pairingRevoked` marks a user's Remove during a session, and the `probe...` names mark
    /// the moment a debug-only security probe acted (evidence/S1-security-device-procedure.md),
    /// so device checks can be timed from the trace; release builds never run a probe.
    public static let lifecycleNames: Set<String> = [
        "launch", "foreground", "background", "locked", "unlocked", "suspended", "terminated",
        "listenerStarted", "listenerFailed", "browserStarted", "browserFailed",
        "peerDirectDial", "peerBrowseDial", "peerAttempt:handshakeFailed", "peerAttempt:wrongPath",
        "peerAttempt:unverifiedPath", "peerAttempt:connectionFailed", "peerAttempt:timedOut",
        "peerSearch:discoveryUnavailable", "peerSearch:deadline", "peerSearch:attempts",
        "pairingRevoked", "probeControlReplay", "probeDataReplay", "probePlaintextGrant",
    ]
}

public struct TraceEntry: Codable, Equatable, Sendable {
    /// Seconds since the trace started (monotonic clock).
    public let t: Double
    public let kind: String
    public let value: String

    public init(t: Double, kind: String, value: String) {
        self.t = t
        self.kind = kind
        self.value = value
    }
}

public struct TraceRecorder: Sendable {
    public let capacity: Int
    private let origin: TimeInterval
    /// A ring once full: `head` is the oldest entry, so a full recorder overwrites one slot
    /// per entry instead of shifting all of them.
    private var entries: [TraceEntry] = []
    private var head = 0
    private var controlLostAt: TimeInterval?
    private var lastGatewayStatus: SessionStatus?
    public private(set) var dropped = 0

    public init(capacity: Int = 4096, origin: TimeInterval) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.origin = origin
    }

    /// Projects a same-process monotonic sample onto this export. Never publish absolute uptime.
    func elapsed(at uptime: TimeInterval) -> TimeInterval { max(0, Self.round(uptime - origin)) }

    /// Retained entries, without copying a wrapped ring just to count it.
    public var count: Int { entries.count }

    /// Oldest first.
    public var all: [TraceEntry] { head == 0 ? entries : Array(entries[head...] + entries[..<head]) }

    /// One entry per event, except `bleFlow`, which adds `bleGrants` at the same time.
    public mutating func record(_ event: TraceEvent, now: TimeInterval) {
        let t = Self.round(now - origin)
        let (kind, value) = Self.describe(event)
        append(TraceEntry(t: t, kind: kind, value: value))
        if case .bleFlow(let sample) = event {
            append(TraceEntry(t: t, kind: "bleGrants", value: BLEFlowSample.grantsValue(sample)))
        }
    }

    /// Record the iPhone timeline in the same vocabulary as the Mac, but time recovery from
    /// the gateway's own retained-client state. A fresh client is not a recovery and an
    /// authenticated control link can recover even without cellular Internet.
    public mutating func recordGatewayStatus(of machine: GatewayMachine, now: TimeInterval) {
        let status = GatewayDriver.traceStatus(of: machine, cellular: machine.cellularAvailable)
        guard status != lastGatewayStatus else { return }
        lastGatewayStatus = status
        record(.status(status), now: now)
        switch machine.status {
        case .controlRecovering:
            if controlLostAt == nil { controlLostAt = now }
        case .serving, .clientConnected:
            finishControlRecovery(now: now)
        case .stopped, .waitingForClient, .authenticating:
            // Reauthentication *within* grace still reports .controlRecovering above.
            controlLostAt = nil
        }
    }

    /// Records status and derives control-recovery durations from status changes.
    public mutating func record(status: SessionStatus, now: TimeInterval) {
        record(.status(status), now: now)
        switch status {
        case .controlRecovering:
            if controlLostAt == nil { controlLostAt = now }
        case .online, .controlConnected, .establishingData:
            finishControlRecovery(now: now)
        case .stopped, .offline:
            controlLostAt = nil
        default:
            break
        }
    }

    private mutating func finishControlRecovery(now: TimeInterval) {
        guard let lost = controlLostAt else { return }
        controlLostAt = nil
        record(.controlRecovered(after: now - lost), now: now)
    }

    /// JSON Lines, for an export the user chooses to share.
    public func exportJSONLines() -> String {
        all.compactMap { (try? TopspotJSON.encoder.encode($0)).map { String(decoding: $0, as: UTF8.self) } }.joined(separator: "\n")
    }

    private mutating func append(_ entry: TraceEntry) {
        guard entries.count == capacity else { return entries.append(entry) }
        entries[head] = entry
        head = (head + 1) % capacity
        dropped += 1
    }

    /// Milliseconds, the resolution of every time a trace writes.
    static func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

    static func describe(_ event: TraceEvent) -> (String, String) {
        switch event {
        case .lifecycle(let name):
            return ("lifecycle", TraceEvent.lifecycleNames.contains(name) ? name : "other")
        case .bluetooth(let availability): return ("bluetooth", availability.rawValue)
        case .status(let status): return ("status", statusName(status))
        case .proposal(let mode, let kind): return ("proposal", "\(mode.rawValue)/\(kind.rawValue)")
        case .decision(let accepted): return ("decision", accepted ? "accepted" : "rejected")
        case .dataLinkReady(let kind): return ("dataLinkReady", kind.rawValue)
        case .dataLinkFailed(let kind): return ("dataLinkFailed", kind.rawValue)
        case .pathObserved(let path, let kind): return ("path", "\(path.rawValue) for \(kind.rawValue)")
        case .resume(let streams): return ("resume", String(streams))
        case .queue(let bytes, let age): return ("queue", "\(bytes) bytes, oldest \(round(age)) s")
        case .cellular(let available): return ("cellular", available ? "available" : "unavailable")
        case .controlRecovered(let duration): return ("controlRecovered", "\(round(duration)) s")
        case .heartbeat(let interval): return ("heartbeat", "\(round(interval)) s")
        case .controlTimeout(let timeout): return ("controlTimeout", timeout.rawValue)
        case .recovery(let settings): return ("recovery", settings.label)
        case .pathAccepted(let path, let kind): return ("pathAccepted", "\(path.rawValue) for \(kind.rawValue)")
        case .creditMode(let mode): return ("creditMode", creditModeName(mode))
        case .bleFlow(let sample): return ("bleFlow", BLEFlowSample.flowValue(sample))
        }
    }

    /// Fixed names for `BLECreditMode`, which has no raw value of its own.
    public static func creditModeName(_ mode: BLECreditMode) -> String {
        switch mode {
        case .awaitingAuthentication: return "awaiting"
        case .sealed: return "sealed"
        case .plaintext: return "plaintext"
        }
    }

    /// Status names without peer identifiers or free text.
    static func statusName(_ status: SessionStatus) -> String {
        switch status {
        case .stopped: return "stopped"
        case .bluetoothUnavailable(let a): return "bluetoothUnavailable(\(a.rawValue))"
        case .permissionDenied: return "permissionDenied"
        case .authenticationRequired: return "authenticationRequired"
        case .connectingControl: return "connectingControl"
        case .authenticating: return "authenticating"
        case .controlConnected: return "controlConnected"
        case .establishingData(let k): return "establishingData(\(k.rawValue))"
        case .online(let k): return "online(\(k.rawValue))"
        case .controlRecovering(let flowing, let attempt):
            return "controlRecovering(\(flowing?.rawValue ?? "none"), attempt \(attempt))"
        case .offline(let reason): return "offline(\(offlineName(reason)))"
        }
    }

    static func offlineName(_ reason: OfflineReason) -> String {
        switch reason {
        case .transportUnavailable: return "transportUnavailable"
        case .peerRejectedMode: return "peerRejectedMode"   // the gateway's free-text reason is not recorded
        case .dataPathFailed(let k): return "dataPathFailed(\(k.rawValue))"
        case .controlLost: return "controlLost"
        case .gatewayStopped: return "gatewayStopped"
        case .noCellular: return "noCellular"
        case .cableDetached: return "cableDetached"
        }
    }
}

/// T1.4: the BLE flow counters a trace keeps, numbers only: what `BLEFlowMetrics` reports,
/// less the figures a demand policy needs but a timeline does not (available credit, unread
/// bytes). `BLEFlowMetrics` counts no fragments, so neither does this; data and control bytes
/// count payload and fragment bytes as `BLEFlowMetrics` documents.
///
/// Written values are bounded so every entry passes `TraceReport` screening (at most 96
/// characters): byte counters saturate at 999 999 999 999, the queue, stall and grant counts
/// at 999 999 999, and the queue age at 99 999.999 s (a non-finite age is written as 0). BLE
/// cannot move a terabyte in one session, so the caps are never reached in practice.
public struct BLEFlowSample: Equatable, Sendable {
    public var dataBytesSent: UInt64
    public var dataBytesReceived: UInt64
    public var queuedDataBytes: Int
    public var oldestQueuedAge: TimeInterval
    public var creditStalls: Int
    public var isCreditStalled: Bool
    public var grantsSent: Int
    public var grantsReceived: Int
    public var controlBytesSent: UInt64
    public var controlBytesReceived: UInt64

    public init(dataBytesSent: UInt64 = 0, dataBytesReceived: UInt64 = 0, queuedDataBytes: Int = 0,
                oldestQueuedAge: TimeInterval = 0, creditStalls: Int = 0, isCreditStalled: Bool = false,
                grantsSent: Int = 0, grantsReceived: Int = 0,
                controlBytesSent: UInt64 = 0, controlBytesReceived: UInt64 = 0) {
        self.dataBytesSent = dataBytesSent
        self.dataBytesReceived = dataBytesReceived
        self.queuedDataBytes = queuedDataBytes
        self.oldestQueuedAge = oldestQueuedAge
        self.creditStalls = creditStalls
        self.isCreditStalled = isCreditStalled
        self.grantsSent = grantsSent
        self.grantsReceived = grantsReceived
        self.controlBytesSent = controlBytesSent
        self.controlBytesReceived = controlBytesReceived
    }

    public init(_ metrics: BLEFlowMetrics) {
        self.init(dataBytesSent: metrics.dataBytesSent, dataBytesReceived: metrics.dataBytesReceived,
                  queuedDataBytes: metrics.queuedDataBytes, oldestQueuedAge: metrics.oldestQueuedAge,
                  creditStalls: metrics.creditStalls, isCreditStalled: metrics.isCreditStalled,
                  grantsSent: metrics.grantsSent, grantsReceived: metrics.grantsReceived,
                  controlBytesSent: metrics.controlBytesSent, controlBytesReceived: metrics.controlBytesReceived)
    }

    /// True when a cumulative counter went down: the endpoint was reset (a new link).
    public func isReset(after previous: BLEFlowSample) -> Bool {
        dataBytesSent < previous.dataBytesSent || dataBytesReceived < previous.dataBytesReceived
            || creditStalls < previous.creditStalls || grantsSent < previous.grantsSent
            || grantsReceived < previous.grantsReceived || controlBytesSent < previous.controlBytesSent
            || controlBytesReceived < previous.controlBytesReceived
    }

    static let byteCap: UInt64 = 999_999_999_999
    static let countCap = 999_999_999
    static let ageCap: TimeInterval = 99_999.999

    static func bytes(_ value: UInt64) -> String { String(min(value, byteCap)) }
    static func count(_ value: Int) -> String { String(min(max(value, 0), countCap)) }
    static func age(_ value: TimeInterval) -> String {
        value.isFinite ? "\(TraceRecorder.round(min(max(value, 0), ageCap)))" : "0.0"
    }

    /// `tx 1200, rx 340, queue 0, age 0.0 s, stalls 2`, then `, stalled` while credit-stalled.
    static func flowValue(_ s: BLEFlowSample) -> String {
        var value = "tx \(bytes(s.dataBytesSent)), rx \(bytes(s.dataBytesReceived)), queue \(count(s.queuedDataBytes)), age \(age(s.oldestQueuedAge)) s, stalls \(count(s.creditStalls))"
        if s.isCreditStalled { value += ", stalled" }
        return value
    }

    /// `grants tx/rx 3/1, control bytes tx/rx 96/40`.
    static func grantsValue(_ s: BLEFlowSample) -> String {
        "grants tx/rx \(count(s.grantsSent))/\(count(s.grantsReceived)), control bytes tx/rx \(bytes(s.controlBytesSent))/\(bytes(s.controlBytesReceived))"
    }
}

/// T1.4: when a BLE flow sample is worth a trace entry, at a rate the caller chooses. Feed it
/// every sample (the apps sample once a second); it answers true for:
///
/// - the first sample, and the first after `reset()`;
/// - a sample whose counters went down (the endpoint was reset), at once;
/// - a sample that differs from the last one recorded, once `interval` has passed since then;
/// - one unchanged sample, `interval` after the last recorded one, after a change: it closes
///   the burst, so `TraceAnalysis` sees an interval in which nothing moved and starts a new
///   run when data moves again.
///
/// Otherwise an unchanged sample is never recorded, so an idle link costs nothing. A busy link
/// costs two entries per `interval` (`bleFlow` and `bleGrants`), so with the recorder's 4096
/// entries a 2 s interval keeps about 68 minutes of continuous BLE traffic.
public struct BLEFlowTraceGate: Equatable, Sendable {
    public let interval: TimeInterval
    private var lastRecordedAt: TimeInterval?
    private var lastRecorded: BLEFlowSample?
    /// True once an unchanged sample has been recorded since the last change.
    private var closed = false

    /// `interval` is clamped to 1-3600 s; a non-finite value means 10 s.
    public init(interval: TimeInterval) {
        self.interval = interval.isFinite ? min(max(interval, 1), 3600) : 10
    }

    public mutating func shouldRecord(_ sample: BLEFlowSample, now: TimeInterval) -> Bool {
        guard let last = lastRecorded, let at = lastRecordedAt else { return mark(sample, now: now, closing: false) }
        let due = now - at >= interval || now < at
        if sample == last {
            guard !closed, due else { return false }
            return mark(sample, now: now, closing: true)
        }
        guard sample.isReset(after: last) || due else { return false }
        return mark(sample, now: now, closing: false)
    }

    /// Forget the last recorded sample, for example when the BLE link closes.
    public mutating func reset() {
        (lastRecorded, lastRecordedAt, closed) = (nil, nil, false)
    }

    private mutating func mark(_ sample: BLEFlowSample, now: TimeInterval, closing: Bool) -> Bool {
        (lastRecorded, lastRecordedAt, closed) = (sample, now, closing)
        return true
    }
}
