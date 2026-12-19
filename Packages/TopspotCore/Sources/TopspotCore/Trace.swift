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
    /// W2.3: the recovery switches this session runs with, as their fixed label ("control",
    /// "hb15", "listener", ...), recorded at session start. Never free text.
    case recovery(RecoverySettings)

    /// Lifecycle names allowed in a trace. Anything else is recorded as "other".
    public static let lifecycleNames: Set<String> = [
        "launch", "foreground", "background", "locked", "unlocked", "suspended", "terminated",
        "listenerStarted", "listenerFailed", "browserStarted", "browserFailed",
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
    private var entries: [TraceEntry] = []
    private var controlLostAt: TimeInterval?
    public private(set) var dropped = 0

    public init(capacity: Int = 4096, origin: TimeInterval) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.origin = origin
    }

    public var all: [TraceEntry] { entries }

    public mutating func record(_ event: TraceEvent, now: TimeInterval) {
        let (kind, value) = Self.describe(event)
        append(TraceEntry(t: Self.round(now - origin), kind: kind, value: value))
    }

    /// Records status and derives control-recovery durations from status changes.
    public mutating func record(status: SessionStatus, now: TimeInterval) {
        record(.status(status), now: now)
        switch status {
        case .controlRecovering:
            if controlLostAt == nil { controlLostAt = now }
        case .online, .controlConnected, .establishingData:
            if let lost = controlLostAt {
                controlLostAt = nil
                record(.controlRecovered(after: now - lost), now: now)
            }
        case .stopped, .offline:
            controlLostAt = nil
        default:
            break
        }
    }

    /// JSON Lines, for an export the user chooses to share.
    public func exportJSONLines() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return entries.compactMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
    }

    private mutating func append(_ entry: TraceEntry) {
        if entries.count == capacity {
            entries.removeFirst()
            dropped += 1
        }
        entries.append(entry)
    }

    private static func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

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
        case .recovery(let settings): return ("recovery", settings.label)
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
