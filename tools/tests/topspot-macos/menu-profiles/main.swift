// Run this file against the actual menu factory twice: Standard and Direct.
// Only values cross this boundary. No helper, proxy, probe, or radio is started.
import Foundation
import TopspotCore

var checks = 0
func check(_ value: Bool, _ message: String) {
    checks += 1
    if !value {
        FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
        exit(1)
    }
}
func screen(_ phase: NativeRoutePhase, _ status: SessionStatus,
            ready: Bool = false, failed: Bool = false, cleanup: Bool = false,
            recheck: Bool = false, removing: Bool = false) -> NativeMenuPresentation {
    MacMenuProfile.present(phase: phase, session: status, proxyReady: ready,
        cleanupUnverified: cleanup, awaitingRecheck: recheck, listenerFailed: failed,
        removingHelper: removing)
}
func retry(_ route: NativeMenuPresentation, _ status: SessionStatus, listener: Bool = false,
           recheck: Bool = false, activate: Bool = false, cleanup: Bool = false) -> MacMenuProfile.Retry? {
    MacMenuProfile.retry(route, session: status, cleanupUnverified: cleanup,
        listenerRetry: listener, internetRecheck: recheck, routeRetry: activate)
}

#if TOPSPOT_NATIVE_ROUTING
check(MacMenuProfile.routesSystemTraffic && MacMenuProfile.connectDisclosure.contains("example.org"),
      "Direct discloses the external probe before Connect")
let accept = screen(.connected, .online(.usb), ready: true)
check(accept.verified && accept.networking == "Active", "Direct requires a proved route")
check(!screen(.connected, .online(.usb)).verified, "Direct cannot accept a missing local relay")
let approval = screen(.awaitingAuthorization, .online(.bluetooth), ready: true)
check(approval.needsApproval && approval.mayRetry, "approval controls survive")
check(retry(approval, .online(.bluetooth), activate: true) == .route(approval: true),
      "a ready path can retry after helper approval")
let partial = screen(.verifyingRoute, .online(.usb), ready: true, recheck: true)
check(!partial.verified && partial.internet == "Retry scheduled", "scheduled recheck is not proof")
check(retry(partial, .online(.usb), recheck: true) == .internetCheck, "keep actionable Internet rechecks")
let held = screen(.recovering, .online(.usb), ready: true)
check(retry(held, .online(.usb)) == nil, "do not retry a held handoff based only on the recovering phase")
let noCellular = screen(.recovering, .offline(.noCellular))
check(retry(noCellular, .offline(.noCellular), activate: true) == nil,
      "Direct cannot retry its route before cellular returns")
let removing = screen(.disconnected, .stopped, removing: true)
check(removing.removingHelper && !removing.mayStart && !removing.mayRetry &&
    removing.title == "Removing networking helper…", "show removal instead of permitting another Connect")
check(!screen(.connected, .online(.usb), ready: true, removing: true).verified,
      "an old success must not appear as verified during removal")
check(screen(.verifyingRoute, .online(.usb), ready: true, recheck: true, removing: true).internet == "Not verified",
      "a stale recheck must not appear scheduled during removal")
let staleApproval = screen(.awaitingAuthorization, .online(.bluetooth), ready: true, removing: true)
check(!staleApproval.needsApproval && !staleApproval.mayRetry, "only removal should be in progress")
check(retry(staleApproval, .online(.bluetooth), listener: true, recheck: true, activate: true) == nil,
      "removal suppresses even stale listener and route actions")
let pendingCleanup = screen(.disconnected, .stopped, cleanup: true, removing: true)
check(pendingCleanup.networking == "Restoration not confirmed", "removing is not proof of restoration")
#else
// A ready, disabled NativeRouteSession deliberately reports .failed for the routing portion.
// The app must not report a broken connection or offer a futile routing retry.
check(!MacMenuProfile.routesSystemTraffic && MacMenuProfile.connectDisclosure.contains("SOCKS5"),
      "Standard discloses the local proxy rather than promising system routing")
let standardRoute = NativeRouteSession(enabled: false) { fatalError("Standard must not start route effects") }
standardRoute.connect()
standardRoute.update(.ready)
let accept = screen(standardRoute.phase, .online(.usb), ready: true)
check(accept.title == "iPhone relay ready" && !accept.mayRetry,
      "Standard's usable relay is not a system-routing failure")
check(accept.relay == "USB" && !accept.verified && accept.internet == "Not verified",
      "Standard reports only what the relay proves")
check(!screen(.connected, .online(.usb), ready: true).verified,
      "even a stale Direct phase cannot grant system Internet to Standard")
check(screen(.failed, .online(.usb), failed: true).title == "Local relay unavailable",
      "show a listener failure rather than a usable relay")
let radioOnly = screen(.establishingData, .controlConnected, ready: true)
check(radioOnly.relay == nil && !radioOnly.verified, "Bluetooth control cannot imply a usable relay")
let missing = screen(.recovering, .offline(.noCellular))
check(!missing.mayRetry && missing.relay == nil, "a local retry cannot restore cellular coverage")
check(screen(.recovering, .offline(.controlLost)).mayRetry, "a spent control recovery can restart")
check(screen(.recovering, .offline(.gatewayStopped)).mayRetry, "a stopped phone session can restart")
check(!screen(.awaitingAuthorization, .online(.usb), ready: true).needsApproval,
      "Standard never asks for system-routing approval")
let noHelper = screen(.disconnected, .stopped, removing: true)
check(!noHelper.removingHelper && noHelper.mayStart, "Standard has no networking helper to remove")
check(retry(accept, .online(.usb), recheck: true, activate: true) == nil, "Standard never retries a Mac route")
#endif
let cleanup = screen(.disconnected, .online(.usb), ready: true, cleanup: true)
check(!cleanup.mayRetry && !cleanup.mayStart && !cleanup.verified &&
    cleanup.title == "Check network restoration", "cleanup outranks even a healthy relay")
check(retry(cleanup, .online(.usb), listener: true, recheck: true, activate: true, cleanup: true) == nil,
      "potential actions cannot bypass unverified restoration")
check(retry(screen(.failed, .online(.usb), failed: true), .online(.usb), listener: true) == .listener,
      "a measured listener failure remains separately retryable")
let ended = SessionStatus.offline(.gatewayStopped)
check(retry(screen(.recovering, ended), ended) == .session, "a terminated gateway session can reconnect")
let permission = SessionStatus.permissionDenied
check(retry(screen(.recovering, permission), permission) == nil, "Retry cannot grant Bluetooth permission")
check(MacMenuProfile.pairingCodeLabel("001023") == "Pairing code: 0 0 1 0 2 3",
      "the pairing accessibility label preserves leading zeroes and separates the digits")
check(screen(.disconnected, .stopped).mayStart, "idle session keeps Connect")
// No selected target means the session status stays stopped through all these radio
// changes. Pairing must consult the actual Bluetooth observation, not the route header.
var firstUse = SessionMachine(pairedPeers: [], localTransports: [.bluetooth], random: SystemRandomSource())
let radioSteps: [(BluetoothAvailability, String?)] = [
    (.unknown, nil), (.unauthorized, "Privacy & Security"), (.poweredOff, "Turn on Bluetooth"),
    (.unsupported, "not support"), (.poweredOn, nil)
]
for (radio, instruction) in radioSteps {
    _ = firstUse.handle(.bluetoothChanged(radio), now: 0)
    let hint = MacMenuProfile.pairingRadioHint(firstUse.bluetooth)
    check(firstUse.status == .stopped && firstUse.bluetooth == radio, "first-use observations are independent of the relay")
    check(instruction.map { hint?.contains($0) == true } ?? (hint == nil),
          "explain blocked pairing and re-enable after radio recovery")
}
print("\(checks) profile assertions.")
print("Mac menu profile \(MacMenuProfile.routesSystemTraffic ? "Direct" : "Standard"): passed.")
