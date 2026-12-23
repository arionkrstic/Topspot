import Foundation

// Only adapters below the real Mac callback and core state machines are inert.
private struct DataLinkClosed: Error {}
private enum LinkEvent { case ready, closed, pathRejected, data(Data) }
private typealias PeerWiFiLinkEvent = LinkEvent
private final class Stream {
    func terminate(_ error: Error) {}
    func deliver(_ bytes: Data) {}
    func send(_ bytes: Data) {}
}
private enum Availability { case stopped, ready, portInUse; var canRetry: Bool { self == .portInUse } }
private final class Endpoint { func start() {} }
private final class Proxy { var mux: Mux?; let endpoint = Endpoint(); func stop() {} }
private struct Secure { var sessionHash = Data([1]) }
private enum MuxSession { static func id(for _: Data) -> String { "fixture" } }
private extension StreamPosition {
    init(_ value: StreamPosition) { self = value }
    var muxState: Self { self }
}
private final class Mux: @unchecked Sendable {
    var isClosed = false, isSuspended = false
    var onClose: ((Error?) -> Void)?
    init(transport: Stream, isOpener: Bool, queue: DispatchQueue, sessionID: String, resumable: Bool) {}
    func start() {}
    func close() { isClosed = true }
    func resume(on stream: Stream, peerStreams: [StreamPosition], _ reply: ([StreamPosition]) -> Void) { reply([]) }
}
private final class Effects: NativeRouteEffects {
    private(set) var invalidations = 0
    var ended: Bool { invalidations != 0 }
    var activationMayHaveReachedHelper: Bool { true }
    var activationFailure: String? { nil }
    var delayed: [(Double, () -> Void)] = []
    var preparation: NativePreparation = .installed
    func greet(_ f: @escaping (Result<Void, NativeProbeFailure>) -> Void) { f(.success(())) }
    func prepare(_ f: @escaping (NativePreparation) -> Void) { f(preparation) }
    func activate(_ f: @escaping (String?) -> Void) { f("utun12") }
    func verify(interface: String, _ f: @escaping (Result<Void, NativeProbeFailure>) -> Void) { f(.success(())) }
    func maintain(interface: String, _ f: @escaping (Bool) -> Void) { f(true) }
    func after(_ seconds: Double, _ f: @escaping () -> Void) { delayed.append((seconds, f)) }
    func invalidate() { invalidations += 1 }
}

private final class Radio { var onAvailability: ((BluetoothAvailability) -> Void)? }
private final class MenuObserver { var notices = 0; func send() { notices += 1 } }

private final class Client: ControlLinkAdapter, DataPathAdapter, WakeScheduler {
    let phone = PeerID("fixture")
    let effects = Effects()
    lazy var routing = NativeRouteSession(enabled: true) { self.effects }
    lazy var driver = SessionDriver(machine: SessionMachine<SystemRandomSource>(pairedPeers: [phone], localTransports: [.peerWiFi, .bluetooth]),
                                     control: self, data: self, scheduler: self, clock: { 0 })
    var status = SessionStatus.stopped, proxyAvailability = Availability.ready
    var streams: [TransportKind: Stream] = [:], dataLinks: [TransportKind: Stream] = [:]
    var secure: Secure? = Secure(), mux: Mux?, muxTransport: TransportKind?, awaitingResume: TransportKind?
    var pendingMuxResume: UInt64?, resumeSerial: UInt64 = 0, resumeWaitGeneration = 0
    static let resumeWait: TimeInterval = 10
    let proxy = Proxy(), muxQueue = DispatchQueue(label: "fixture.mux")
    var lastProxyUsable = false, powerEligible = false
    func applyKeepAwake() { powerEligible = proxyIsUsable } // Observe eligibility, not an OS assertion.
    func sendBluetoothData(_ bytes: Data) {}
    func connectControl(to peer: PeerID) {}; func authenticate(_ peer: PeerID) {}; func disconnectControl() {}
    func sendControl(_ bytes: Data) -> Bool { true }
    func openData(_ kind: TransportKind) {}
    func closeData(_ kind: TransportKind) { dataLinks.removeValue(forKey: kind); detach(kind) }
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {}

    // PRODUCTION PAIRING RADIO GETTER
    let central = Radio(), objectWillChange = MenuObserver()
    // Replaced with the shipping subscription by the harness; neither radios nor menus open.
    func wireRadio() {
        // PRODUCTION RADIO SUBSCRIPTION
    }

    // PRODUCTION ADAPTER METHODS

    func ready(_ kind: TransportKind) {
        let stream = Stream(); streams[kind] = stream; dataLinks[kind] = stream
        dataEvent(.ready, kind: kind)
    }
    func start(_ mode: DataMode) {
        driver.onStatus = { [unowned self] status in
            self.status = status; updateRoutingReadiness() // No traffic sampling or real OS callbacks.
        }
        routing.connect()
        for event: SessionEvent in [.userSelectMode(mode), .bluetoothChanged(.poweredOn), .userConnect(phone),
                .controlConnected(phone), .peerAuthenticated(phone), .received(.gatewayStatus(.init(cellularAvailable: true))),
                .received(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth])))] { driver.post(event) }
        accept()
    }
    func accept() {
        guard let proposal = driver.machine.pendingProposal else { fatalError("fixture expected negotiated link") }
        driver.post(.received(.modeDecision(.init(proposalID: proposal.id, accepted: true))))
    }
    func positions(_ kind: TransportKind) { dataEvent(.data(try! ResumeRecord.encode([])), kind: kind) }
    func lose(_ kind: TransportKind) { dataEvent(.closed, kind: kind) }
}

@main private struct Checks {
    @MainActor static func main() async {
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ text: String) {
            checks += 1
            if !condition { failures += 1; print("FAIL: " + text) }
        }
        for (old, new, mode, next): (TransportKind, TransportKind, DataMode, DataMode) in [
                (.peerWiFi, .bluetooth, .peerWiFiOnly, .bluetoothOnly), (.bluetooth, .peerWiFi, .bluetoothOnly, .peerWiFiOnly)] {
            let c = Client()
            c.start(mode); c.ready(old)
            precondition(c.routing.phase == .connected && c.proxyIsUsable)
            check(c.powerEligible, "initial mux attachment must refresh power eligibility")
            c.driver.post(.userSelectMode(next)); c.accept(); c.ready(new)
            check(c.driver.machine.active == new && c.awaitingResume == new, "replacement must be selected")
            check(c.routing.phase == .recovering && !c.effects.ended, "do not retire route in synchronous old-link close")
            check(!c.powerEligible, "do not hold for link waiting for positions")
            check(!c.routing.canRetryRoute, "a held handoff is not actionable route recovery")
            c.routing.retry()
            check(c.effects.invalidations == 0 && c.routing.phase == .recovering, "Retry must not retire a route held for a healthy handoff")
            c.positions(new)
            await withCheckedContinuation { done in c.muxQueue.async { DispatchQueue.main.async { done.resume() } } }
            check(c.proxyIsUsable && c.powerEligible, "installed mux resumes opt-in power eligibility with no later status event")
            check(c.routing.phase == .verifyingRoute && !c.effects.ended, "old proof must not survive handoff")
            c.effects.delayed.last { $0.0 == 2 }?.1()
            check(c.routing.phase == .connected && !c.effects.ended, "fresh proof on original route")
            c.lose(new)
            check(c.effects.ended && c.routing.cleanupUnverified && !c.powerEligible, "real link loss must still retire the owner")
        }
        let hung = Client()
        hung.start(.peerWiFiOnly); hung.ready(.peerWiFi)
        hung.driver.post(.userSelectMode(.bluetoothOnly)); hung.accept(); hung.ready(.bluetooth)
        hung.effects.delayed.last { $0.0 == 1.5 }?.1()
        check(hung.effects.invalidations == 1 && hung.routing.cleanupUnverified && !hung.powerEligible, "no indefinite hold if replacement stalls")
        for (preparation, phase): (NativePreparation, NativeRoutePhase) in [
                (.approval, .awaitingAuthorization), (.unavailable, .failed)] {
            let c = Client()
            c.effects.preparation = preparation
            c.start(.peerWiFiOnly); c.ready(.peerWiFi)
            let route = c.routing
            check(route.phase == phase && route.canRetryRoute, "ready relay plus clean helper recovery remains retryable")
            let originalDetail = route.detail, invalidations = c.effects.invalidations
            var eligibility: [Bool] = []
            route.changed = { [unowned route] in eligibility.append(route.canRetryRoute) }
            route.update(.unavailable)
            check(!route.canRetryRoute && eligibility == [false], "independent route observers see Retry disappear at relay loss")
            let notifications = eligibility.count
            route.update(.preparingListener)
            route.update(.preparingListener)
            check(eligibility.count == notifications, "unchanged Retry eligibility does not notify observers")
            route.update(.ready)
            check(route.canRetryRoute && eligibility == [false, true], "independent route observers see Retry return without a phase transition")
            check(route.phase == phase && route.detail == originalDetail && c.effects.invalidations == invalidations,
                  "readiness notifications alone preserve the pending helper recovery")
        }
        let idle = Client()
        idle.wireRadio()
        idle.central.onAvailability?(.unknown) // prime the driver's stopped-state observation
        idle.central.onAvailability?(.unauthorized)
        check(idle.driver.machine.status == .stopped && idle.pairingBluetooth == .unauthorized
                && idle.objectWillChange.notices == 1, "first-use Pair controls must observe denied Bluetooth even with unchanged stopped status")
        idle.central.onAvailability?(.unauthorized)
        check(idle.objectWillChange.notices == 1, "a duplicate Bluetooth event must not refresh idle Pair controls")
        idle.central.onAvailability?(.poweredOn)
        check(idle.driver.machine.status == .stopped && idle.pairingBluetooth == .poweredOn
                && idle.objectWillChange.notices == 2, "recovery must enable Pair without an unrelated session event")
        checkRecoveryPresentation(check)
        await checkRemovalRace(check)
        if failures > 0 { exit(1) }
        print("PASS: \(checks) Mac app-state checks: both handoffs preserve the owner and require fresh proof; loss/stall retire it. Power, restoration, deferred removal, and Retry use inert adapters.")
    }
}
