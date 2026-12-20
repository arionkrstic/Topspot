import Foundation

/// User-facing wording for a session state, shared by the Mac menu and the iPhone app.
/// A Bluetooth control link alone is never described as Internet access.
public struct StatusPresentation: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case neutral, working, good, warning, problem }

    public let title: String
    public let detail: String?
    public let tone: Tone
    public let hasInternet: Bool

    public init(_ status: SessionStatus) {
        hasInternet = status.hasInternet
        switch status {
        case .stopped:
            title = "Not connected"; detail = nil; tone = .neutral
        case .bluetoothUnavailable(let availability):
            title = "Bluetooth is off"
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
            title = "Bluetooth connected"; detail = "No Internet yet"; tone = .working
        case .establishingData(let kind):
            title = "Connecting"; detail = "Starting \(Self.name(kind))"; tone = .working
        case .online(let kind):
            title = "Relay connected"; detail = "Using \(Self.name(kind))"; tone = .good
        case .controlRecovering(let flowing, _):
            title = "Reconnecting Bluetooth"
            detail = flowing.map { "Still using \(Self.name($0)) for now" } ?? "No Internet while reconnecting"
            tone = .warning
        case .offline(let reason):
            title = "Offline"; detail = Self.explain(reason); tone = .problem
        }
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
