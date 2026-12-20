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

/// These modes are intentionally disjoint. The ordinary app starts a local relay, not
/// a VPN or a system service; an installed experimental provider is not evidence that
/// Connect used it. A future Ethernet host must supply its own validated evidence.
public enum MacConnectProfile: Equatable, Sendable {
    case relayOnly, legacyHelperComparison

    public var connectHelp: String {
        switch self {
        case .relayOnly: return "Connect starts the iPhone relay for apps configured to use it. It doesn’t change your Mac’s network settings."
        case .legacyHelperComparison: return "Legacy helper comparison: Connect requests a system route. Topspot checks Apple’s connectivity page or example.org before reporting Internet access."
        }
    }
}

/// A current local Mux attachment, not evidence of a successful phone socket or
/// an active Mac network extension. Clear old readiness at the start of a handoff.
/// A late completion from a replaced stream (even of the same transport) does
/// not reattach it. Used on the Mac controller's serial owning queue.
public struct MacRelayAttachment: Sendable {
    public struct Ticket: Equatable, Sendable {
        fileprivate let transport: TransportKind
        fileprivate let id: UUID
    }
    public private(set) var attached: TransportKind?
    private var pending: Ticket?
    public var isPending: Bool { pending != nil }

    public init() {}

    public mutating func begin(_ transport: TransportKind) -> Ticket {
        let ticket = Ticket(transport: transport, id: UUID())
        attached = nil
        pending = ticket
        return ticket
    }

    public func expects(_ ticket: Ticket) -> Bool { pending == ticket }

    @discardableResult public mutating func confirm(_ ticket: Ticket) -> Bool {
        guard expects(ticket) else { return false }
        pending = nil
        attached = ticket.transport
        return true
    }

    public mutating func invalidate(_ kind: TransportKind? = nil) {
        if kind == nil || kind == attached { attached = nil }
        if kind == nil || kind == pending?.transport { pending = nil }
    }
}

/// One decision shared by the menu and its status-bar icon. An open listener or a
/// proposed handoff alone never makes an application-ready relay.
public enum MacRelayEvidence {
    public static func usable(session: SessionStatus, attached: TransportKind?, listenerReady: Bool, muxReady: Bool) -> Bool {
        guard listenerReady, muxReady, let attached else { return false }
        switch session {
        case .online(let kind), .controlRecovering(.some(let kind), _): return kind == attached
        default: return false
        }
    }
}

/// Primary Mac readout. A paired phone, healthy relay, accepted helper request and an
/// ordinary Wi-Fi HTTP success are all weaker evidence than a verified system route.
public struct NativeMenuPresentation: Equatable, Sendable {
    public let title: String
    public let internet: String
    public let networking: String
    public let relay: String?
    public let verified: Bool
    public let mayStart: Bool
    public let mayRetry: Bool
    public let needsApproval: Bool
    public let icon: String

    public init(profile: MacConnectProfile, phase: NativeRoutePhase, session: SessionStatus, proxyReady: Bool, cleanupUnverified: Bool, awaitingRecheck: Bool = false) {
        let path: TransportKind?
        switch session {
        case .online(let kind): path = kind
        case .controlRecovering(let kind, _): path = kind
        default: path = nil
        }
        let relayReady = path != nil && proxyReady
        relay = relayReady ? path.map { StatusPresentation.name($0) } : nil
        if profile == .relayOnly {
            verified = false; internet = "Not verified"
            needsApproval = false; mayRetry = false
            mayStart = phase == .disconnected && !cleanupUnverified
            if cleanupUnverified {
                title = "Check network restoration"; networking = "Restoration not confirmed"; icon = "exclamationmark.triangle"
            } else {
                networking = "Not managed by Topspot"
                let phone = StatusPresentation(session)
                switch session {
                case .online:
                    title = relayReady ? "iPhone relay ready" : "Preparing the iPhone relay"
                    icon = relayReady ? "cable.connector" : "ellipsis.circle"
                case .controlConnected: title = "iPhone authenticated"; icon = "ellipsis.circle"
                case .stopped: title = "Disconnected"; icon = "antenna.radiowaves.left.and.right.slash"
                default:
                    title = phone.title
                    icon = phone.tone == .problem || phone.tone == .warning ? "exclamationmark.triangle" : "ellipsis.circle"
                }
            }
            return
        }
        verified = phase == .connected && relayReady && !cleanupUnverified
        if verified { internet = "Verified" }
        else if phase == .verifyingRoute && !cleanupUnverified { internet = awaitingRecheck ? "Check expired" : "Checking…" }
        else { internet = "Not verified" }
        needsApproval = phase == .awaitingAuthorization && !cleanupUnverified
        mayStart = phase == .disconnected && !cleanupUnverified
        mayRetry = (phase == .awaitingAuthorization || phase == .failed || phase == .recovering) && !cleanupUnverified
        if cleanupUnverified {
            title = "Check network restoration"; networking = "Restoration not confirmed"
            icon = "exclamationmark.triangle"
            return
        }
        switch phase {
        case .disconnected:
            title = "Disconnected"; networking = "Not active"; icon = "antenna.radiowaves.left.and.right.slash"
        case .authenticating:
            title = "Connecting to iPhone"; networking = "Not active"; icon = "ellipsis.circle"
        case .establishingData:
            title = "Starting the iPhone link"; networking = "Not active"; icon = "ellipsis.circle"
        case .preparingRelay:
            title = "Preparing the iPhone relay"; networking = "Not active"; icon = "ellipsis.circle"
        case .preparingSystemNetworking:
            title = "Preparing Mac networking"; networking = "Preparing"; icon = "ellipsis.circle"
        case .awaitingAuthorization:
            title = "Mac approval needed"; networking = "Waiting for approval"; icon = "lock.circle"
        case .activatingInterface:
            title = "Activating Mac networking"; networking = "Activating"; icon = "ellipsis.circle"
        case .verifyingRoute:
            title = awaitingRecheck ? "Internet check expired" : "Verifying the iPhone route"
            networking = "Awaiting verification"; icon = awaitingRecheck ? "clock" : "ellipsis.circle"
        case .connected:
            title = verified ? "Connected to iPhone" : "iPhone link interrupted"
            networking = verified ? "Active" : "Not verified"
            icon = verified ? "antenna.radiowaves.left.and.right" : "exclamationmark.triangle"
        case .recovering:
            title = "Recovering connection"; networking = "Not verified"; icon = "arrow.triangle.2.circlepath"
        case .failed:
            title = "Mac connection needs attention"; networking = "Not verified"; icon = "exclamationmark.triangle"
        }
    }
}
