import TopspotCore

/// The flag belongs to the application target, not to the shared Swift package.
/// Both menu surfaces must describe the same build and the same observed state.
enum MacMenuProfile {
    #if TOPSPOT_NATIVE_ROUTING
    static let routesSystemTraffic = true
    #else
    static let routesSystemTraffic = false
    #endif

    static let connectDisclosure = routesSystemTraffic
        ? "Requests system-wide routing through your iPhone. While connected, Topspot periodically checks Apple’s connectivity page or example.org."
        : "Only apps configured for the local SOCKS5 proxy use your iPhone. Your Mac’s network settings stay unchanged."

    /// Pairing happens outside a relay session. The relay status is still .stopped
    /// on first use even when the radio has explicitly refused access.
    static func pairingRadioHint(_ radio: BluetoothAvailability) -> String? {
        switch radio {
        case .unauthorized: return "On this Mac, allow Topspot under System Settings → Privacy & Security → Bluetooth."
        case .poweredOff: return "Turn on Bluetooth on this Mac to pair your iPhone."
        case .unsupported: return "This Mac does not support Bluetooth LE pairing."
        case .unknown, .poweredOn: return nil
        }
    }

    static func pairingCodeLabel(_ code: String) -> String {
        "Pairing code: " + code.map(String.init).joined(separator: " ")
    }

    static func present(phase: NativeRoutePhase, session: SessionStatus, proxyReady: Bool,
                        cleanupUnverified: Bool, awaitingRecheck: Bool,
                        listenerFailed: Bool, removingHelper: Bool) -> NativeMenuPresentation {
        NativeMenuPresentation(phase: phase, session: session, proxyReady: proxyReady,
            cleanupUnverified: cleanupUnverified, awaitingRecheck: awaitingRecheck,
            routesSystemTraffic: routesSystemTraffic, listenerFailed: listenerFailed,
            removingHelper: removingHelper)
    }

    enum Retry: Equatable {
        case listener, internetCheck, route(approval: Bool), session

        var title: String {
            switch self {
            case .listener: return "Retry local relay"
            case .internetCheck: return "Check Internet again"
            case .route(let approval): return approval ? "Retry after approval" : "Retry connection"
            case .session: return "Retry connection"
            }
        }
    }

    static func retry(_ route: NativeMenuPresentation, session: SessionStatus, cleanupUnverified: Bool,
                      listenerRetry: Bool, internetRecheck: Bool, routeRetry: Bool) -> Retry? {
        guard !route.removingHelper, !cleanupUnverified else { return nil }
        if listenerRetry && StatusPresentation(session).relayLinkReady { return .listener }
        if routesSystemTraffic && internetRecheck { return .internetCheck }
        if routesSystemTraffic && routeRetry && route.relay != nil { return .route(approval: route.needsApproval) }
        guard route.mayRetry else { return nil }
        // A fresh session helps only after a terminal stop. It can't restore a missing
        // cable, permissions or cellular, or replace an ongoing handoff.
        switch session {
        case .stopped, .authenticationRequired, .offline(.controlLost), .offline(.gatewayStopped): return .session
        default: return nil
        }
    }
}
