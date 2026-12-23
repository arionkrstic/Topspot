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

/// Display only. Neither names nor discovery metadata select or authorize a peer.
public enum PhoneLabels {
    public static func clean(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return String(name.prefix(32))
    }

    public static func names(for phones: [PeerID], aliases: [PeerID: String]) -> [PeerID: String] {
        var names: [PeerID: String] = [:]
        var used = Set<String>()
        // Reserve unnamed labels first, so an alias cannot impersonate a fallback.
        let ordered = phones.sorted { $0.raw < $1.raw }
        for (index, phone) in ordered.enumerated() where aliases[phone].flatMap(clean) == nil {
            let label = phones.count == 1 ? "iPhone" : "iPhone \(index + 1)"
            names[phone] = label
            used.insert(label.lowercased())
        }
        for phone in ordered {
            guard let alias = aliases[phone].flatMap(clean) else { continue }
            var label = alias, suffix = 1
            while !used.insert(label.lowercased()).inserted {
                suffix += 1
                label = "\(alias) (\(suffix))"
            }
            names[phone] = label
        }
        return names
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
    public let removingHelper: Bool
    public let icon: String

    public init(phase: NativeRoutePhase, session: SessionStatus, proxyReady: Bool, cleanupUnverified: Bool,
                awaitingRecheck: Bool = false, routesSystemTraffic: Bool = true, listenerFailed: Bool = false,
                removingHelper: Bool = false) {
        let path: TransportKind?
        switch session {
        case .online(let kind): path = kind
        case .controlRecovering(let kind, _): path = kind
        default: path = nil
        }
        let relayReady = path != nil && proxyReady
        let removalInProgress = routesSystemTraffic && removingHelper
        self.removingHelper = removalInProgress
        relay = relayReady ? path.map { StatusPresentation.name($0) } : nil
        verified = routesSystemTraffic && phase == .connected && relayReady && !cleanupUnverified && !removalInProgress
        if verified { internet = "Verified" }
        else if routesSystemTraffic && phase == .verifyingRoute && !cleanupUnverified && !removalInProgress {
            internet = awaitingRecheck ? "Retry scheduled" : "Checking…"
        } else { internet = "Not verified" }
        needsApproval = routesSystemTraffic && phase == .awaitingAuthorization && !cleanupUnverified && !removalInProgress
        mayStart = phase == .disconnected && !cleanupUnverified && !removalInProgress
        if removalInProgress {
            mayRetry = false; title = "Removing networking helper…"; icon = "hourglass"
            networking = cleanupUnverified ? "Restoration not confirmed" : "Removal in progress"
            return
        }
        if cleanupUnverified {
            mayRetry = false; title = "Check network restoration"; networking = "Restoration not confirmed"
            icon = "exclamationmark.triangle"
            return
        }
        if !routesSystemTraffic {
            // Standard doesn't install a route. Its internal route phase can be .failed even
            // while apps can use the local proxy. Give the user the relay's actual state.
            let transport = StatusPresentation(session)
            networking = "Unchanged (relay only)"
            // SessionMachine ignores another Connect to the same running peer unless
            // that session stopped recovering or the gateway stopped. Cellular/permission
            // changes arrive as events; don't offer a retry button that cannot fix them.
            switch session {
            case .authenticationRequired, .offline(.controlLost), .offline(.gatewayStopped):
                mayRetry = !mayStart
            default:
                mayRetry = false
            }
            if relayReady {
                title = "iPhone relay ready"; icon = "link"
            } else if path != nil {
                title = listenerFailed ? "Local relay unavailable" : "Preparing local relay"
                icon = listenerFailed ? "exclamationmark.triangle" : "ellipsis.circle"
            } else if session == .stopped {
                title = mayStart ? "Disconnected" : "Connecting to iPhone"
                icon = mayStart ? "link.badge.plus" : "ellipsis.circle"
            } else {
                title = transport.title
                icon = transport.tone == .problem ? "exclamationmark.triangle" : "ellipsis.circle"
            }
            return
        }
        mayRetry = phase == .awaitingAuthorization || phase == .failed || phase == .recovering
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
            title = awaitingRecheck ? "Internet unverified · retrying" : "Checking Internet…"
            networking = "Interface active; Internet not verified"; icon = awaitingRecheck ? "clock" : "ellipsis.circle"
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
