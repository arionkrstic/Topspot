import Foundation

/// User-facing wording for a session state, shared by the Mac menu and the iPhone app.
/// A Bluetooth control link alone is never described as Internet access.
public struct StatusPresentation: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case neutral, working, good, warning, problem }

    public let title: String
    public let detail: String?
    public let tone: Tone
    /// Data-path readiness, not an independently verified Internet transaction.
    public let relayLinkReady: Bool
    @available(*, deprecated, renamed: "relayLinkReady")
    public var hasInternet: Bool { relayLinkReady }

    public init(_ status: SessionStatus) {
        relayLinkReady = status.hasInternet
        switch status {
        case .stopped:
            title = "Not connected"; detail = nil; tone = .neutral
        case .bluetoothUnavailable(let availability):
            title = availability == .unsupported ? "Bluetooth LE not supported" : "Bluetooth is off"
            detail = availability == .unsupported ? "This device has no Bluetooth LE." : "Turn on Bluetooth to connect."
            tone = .problem
        case .permissionDenied:
            title = "Bluetooth permission needed"; detail = "Allow Bluetooth for Topspot in Settings."; tone = .problem
        case .authenticationRequired:
            title = "Pairing required"; detail = "This iPhone is not paired, or its pairing was removed."; tone = .problem
        case .connectingControl:
            title = "Looking for your iPhone"; detail = "Over Bluetooth"; tone = .working
        case .authenticating:
            title = "Verifying your iPhone"; detail = nil; tone = .working
        case .controlConnected:
            title = "Bluetooth connected"; detail = "No data link yet"; tone = .working
        case .establishingData(let kind):
            title = "Connecting"; detail = "Starting \(Self.name(kind))"; tone = .working
        case .online(let kind):
            title = "Relay ready"; detail = "Using \(Self.name(kind)) · Internet not verified"; tone = .good
        case .controlRecovering(let flowing, _):
            title = "Reconnecting Bluetooth"
            detail = flowing.map { "Data link: \(Self.name($0)) · Internet not verified" } ?? "No data link while reconnecting"
            tone = .warning
        case .offline(let reason):
            title = "Offline"; detail = Self.explain(reason); tone = .problem
        }
    }

    /// Requested policy and actual relay path are distinct while a handoff is in flight.
    /// Never call a proposed path, or a control-only/recovering-without-data link, "in use".
    public static func transportMismatch(requested: DataMode, observed: SessionStatus) -> String? {
        let actual: TransportKind?
        switch observed {
        case .online(let path): actual = path
        case .controlRecovering(let flowing, _): actual = flowing
        default: actual = nil
        }
        guard let actual, !requested.allowedTransports.contains(actual) else { return nil }
        return "Requested: " + modeName(requested) + "; currently using " + name(actual) + "."
    }

    /// A missing rate is not proof of idle; an observed numeric zero is. Bound before
    /// conversion so an invalid source never traps or presents a fabricated measurement.
    public static func measuredBytesPerSecond(_ value: Double) -> Int64? {
        guard value.isFinite, value >= 0, value < 1e18 else { return nil }
        return Int64(value)
    }

    public static func elapsed(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return nil }
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let pad = { (n: Int) in n < 10 ? "0" + String(n) : String(n) }
        return h > 0 ? "\(h):" + pad(m) + ":" + pad(s) : "\(m):" + pad(s)
    }

    public static func name(_ kind: TransportKind) -> String {
        switch kind {
        case .bluetooth: return "Bluetooth"
        case .peerWiFi: return "peer-to-peer Wi-Fi"
        case .usb: return "USB"
        }
    }

    public static func explain(_ reason: OfflineReason) -> String {
        switch reason {
        case .transportUnavailable(.notSupportedLocally(let mode)): return "\(modeName(mode)) isn't available on this Mac."
        case .transportUnavailable(.notSupportedByPeer(let mode)): return "Your iPhone can't use \(modeName(mode)) right now."
        case .transportUnavailable(.cableNotAttached): return "Connect a USB cable to use USB only."
        case .transportUnavailable(.allCandidatesFailed): return "No connection method worked."
        case .peerRejectedMode(let reason): return "Your iPhone declined" + (reason.map { ": \($0)." } ?? ".")
        case .dataPathFailed(let kind): return "\(name(kind).prefix(1).uppercased() + name(kind).dropFirst()) stopped working. Retrying."
        case .controlLost: return "Lost the Bluetooth connection to your iPhone."
        case .gatewayStopped: return "Topspot was stopped on your iPhone."
        case .noCellular: return "Your iPhone has no cellular connection."
        case .cableDetached: return "The USB cable was disconnected."
        }
    }

    public static func modeName(_ mode: DataMode) -> String {
        switch mode {
        case .auto: return "Auto"
        case .bluetoothOnly: return "Bluetooth only"
        case .peerWiFiOnly: return "Peer-to-peer Wi-Fi only"
        case .usbOnly: return "USB only"
        }
    }
}
