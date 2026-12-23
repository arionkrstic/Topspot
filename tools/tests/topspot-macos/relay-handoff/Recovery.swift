import Foundation

// The UI's passive check is exercised with a recorded ownership/OS observation, not real interfaces.
private enum NativeRouteRemoval {
    static var requested: [String] = []
    static var result = false
    static func confirmed(interface: String, index: UInt32, serviceID: String) -> Bool {
        requested.append("\(interface)#\(index)#\(serviceID)")
        return result
    }
}
@MainActor private final class RoutingHelperClient {
    struct Failure: Error {}
    static var onBegin: ((CheckedContinuation<Void, Error>) -> Void)?
    func remove() async throws {
        // Hold the removal task in flight without touching service registration.
        if let onBegin = Self.onBegin { try await withCheckedThrowingContinuation(onBegin) }
    }
}
private final class RecoverySession {
    var phase = NativeRoutePhase.disconnected, detail = "Restoration requested; not independently verified."
    var cleanupUnverified = true, cleanupInterface: String? = nil, wantsRoute = false
    var observed: (() -> Void)?
    var connects = 0
    func connect() { connects += 1 }
    func observedRestoration(of name: String) {
        guard cleanupInterface == name else { return }
        cleanupUnverified = false
        observed?() // Can synchronously advance and supply a new generation's receipt.
    }
}
private final class Recovery {
    let session = RecoverySession()
    var phase = NativeRoutePhase.disconnected, detail = "", timeline = NativeRouteTimeline()
    var cleanupUnverified = false, cleanupTick = 0, removing = false, stopped = 0
    func stop() { stopped += 1 }
    var useCloudflareIPv6DNS = false, sessionUseCloudflareIPv6 = false
    var removal: (name: String, index: UInt32, serviceID: String)?
    // PRODUCTION RECOVERY METHODS
    func refresh() { sync() }
}
func checkRecoveryPresentation(_ check: (Bool, String) -> Void) {
    let r = Recovery()
    r.refresh()
    r.remove()
    check(r.stopped == 0 && !r.removing, "a stale confirmation cannot unregister a helper during unverified cleanup")
    let active = Recovery(); active.session.phase = .connected; active.session.cleanupUnverified = false
    active.refresh(); active.remove()
    check(active.stopped == 0 && !active.removing, "do not unregister if the user reconnected after opening the dialog")
    check(!r.detail.lowercased().contains("remove the helper"), "no instructions to use a disabled removal action")
    r.checkRestoration()
    check(NativeRouteRemoval.requested.isEmpty && r.cleanupUnverified && !r.canCheckRestoration, "no check or restoration claim without a receipt")
    r.session.cleanupInterface = "utun40"
    r.removal = ("utun41", 2, "earlier")
    r.checkRestoration()
    check(NativeRouteRemoval.requested.isEmpty && r.removal != nil && !r.canCheckRestoration, "do not check or discard an unrelated interface receipt")
    r.removal = ("utun40", 3, "current")
    r.checkRestoration()
    check(r.canCheckRestoration && r.session.cleanupUnverified && r.removal?.serviceID == "current", "keep the gate closed when the OS evidence is inconclusive")
    NativeRouteRemoval.result = true
    r.session.observed = { r.removal = ("utun42", 4, "next"); r.refresh() }
    r.checkRestoration()
    check(!r.session.cleanupUnverified && r.removal?.serviceID == "next", "clearing an old receipt must preserve a new synchronous receipt")
    check(!r.canCheckRestoration && r.detail.isEmpty, "do not display a stale unresolved warning after confirmed cleanup while disconnected")
}


// Compile the real Connect handler alongside the real route removal/connect handlers.
private final class ConnectClient {
    enum Event { case userConnect(String) }
    struct Driver {
        var dialled: [String] = []
        mutating func post(_ event: Event) { if case .userConnect(let phone) = event { dialled.append(phone) } }
    }
    let routing = Recovery()
    let selectedPhone: String? = "fixture", availablePhones = ["fixture"]
    var sessionPhone: String?, knownGateway: String? = "fixtureGateway"
    var calls: [String] = [], driver = Driver()
    func cancelPairing() { calls.append("cancelPairing") }
    func retireMux() { calls.append("retireMux") }
    func clearDiscoveryMemory() { calls.append("clearDiscoveryMemory") }
    func updateRoutingReadiness() { calls.append("updateRoutingReadiness") }
    func startSampling() { calls.append("startSampling") }
    // PRODUCTION CONNECT METHOD
}

@MainActor func checkRemovalRace(_ check: (Bool, String) -> Void) async {
    for succeeds in [true, false] {
        let c = ConnectClient(), r = c.routing
        r.session.cleanupUnverified = false
        r.refresh()
        let suspended: CheckedContinuation<Void, Error> = await withCheckedContinuation { started in
            RoutingHelperClient.onBegin = { started.resume(returning: $0) }
            r.remove()
            check(r.removing && r.phase == .disconnected, "removal is gated before its async work starts")
            c.connect()
            check(c.calls.isEmpty && c.driver.dialled.isEmpty && c.sessionPhone == nil
                    && c.knownGateway == "fixtureGateway", "Connect cannot change the relay during pending removal")
        }
        RoutingHelperClient.onBegin = nil
        c.connect()
        check(r.removing && c.calls.isEmpty && c.driver.dialled.isEmpty && r.session.connects == 0,
              "Connect cannot change the relay while removal is suspended")
        if succeeds { suspended.resume() } else { suspended.resume(throwing: RoutingHelperClient.Failure()) }
        while r.removing { await Task.yield() }
        check(r.detail.hasPrefix(succeeds ? "Helper unregistered" : "Could not unregister")
                && c.driver.dialled.isEmpty && r.session.connects == 0, "completion does not replay a refused Connect")
        c.connect()
        check(!r.removing && c.driver.dialled == ["fixture"] && r.session.connects == 1 && c.calls.contains("startSampling"),
              "after removal finishes, only a new Connect starts the phone and route")
    }
}
