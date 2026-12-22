// Only the OS, app model and counters are inert. The actual background task,
// expiry callback, departure/return ordering and sample prefix are extracted.
import Foundation
typealias UIBackgroundTaskIdentifier = Int
extension Int { static let invalid = -1 }
final class UIApplication {
    static let shared = UIApplication()
    enum State { case active, background }
    var applicationState = State.active, isProtectedDataAvailable = true
    var issued = 0, ended: [Int] = [], deny = false, expireDuringBegin = false
    var callbacks: [() -> Void] = []
    func beginBackgroundTask(withName: String, expirationHandler: @escaping () -> Void) -> Int {
        if deny { return .invalid }
        issued += 1; callbacks.append(expirationHandler)
        if expireDuringBegin { expirationHandler() }
        return issued
    }
    func endBackgroundTask(_ id: Int) { ended.append(id) }
}
final class Monitor { var showingVideo = true }
struct Reading { var rx: Int64 = 0, tx: Int64 = 0, active = 1, totalConnections = 1 }
final class Counter { var value = Reading(); func snapshot() -> Reading { value }; func reset() { value = Reading() } }
struct Socks { var counter = Counter(); func start() throws {}; func stop() {} }
struct GatewayTraffic {}
struct PublishedTraffic { func set(_ value: GatewayTraffic) {} }
struct Activity { func start() {}; func end() {} }
enum TraceEvent { case recovery(Int) }
struct Meter {
    var last = Reading(), downRate = 0, upRate = 0
    mutating func reset() { self = Meter() }
    mutating func record(_ value: Reading) { last = value }
}
enum TransportKind: CaseIterable { case bluetooth, peerWiFi, usb }
final class Channel { var isEstablished = true }
final class Machine {
    var active: TransportKind?, client: Int?
    enum Event { case background, foreground, usbAttachment(Bool), userStart, userStop }
    var onPost: ((Event) -> Void)?
    var events: [Event] = []
    func post(_ event: Event) { events.append(event); onPost?(event) }
    func canFinishTransfer(openConnections: Int, newConnections: Int, progressing: Bool) -> Bool {
        openConnections > 0 && newConnections == 0 && progressing
    }
}
final class Controller {
    let socks = Socks(), driver = Machine(), gateway = Machine(), trafficMonitor: Monitor? = Monitor()
    var running = true, activeClient: Int?, activeTransport: TransportKind?, awaitingTrafficAfterReturn = false
    var liveConnectionID: UUID?, connectionAtDeparture: UUID?, transferProgress = RelayProgressWindow()
    var streams: [TransportKind:Int] = [:], bleData: Channel? = Channel()
    let traffic = PublishedTraffic(), activity = Activity()
    static let recovery = 0
    var identity: Int? = 1, secure: Int?, bluetoothCentral: UUID?, quarantined = false
    func record(_ event: TraceEvent) {}
    func stopSampling() {}; func startSampling() {}; func endMux() {}; func beginControlSession() {}
    func close(_ path: TransportKind) { streams[path] = nil }
    init() {
        driver.onPost = { [weak self] event in
            if case .userStop = event { self?.transition(peer: nil, path: nil) }
        }
        transition(peer: 1, path: .peerWiFi)
    }
    func transition(peer: Int?, path: TransportKind?, established: Bool = true) {
        gateway.client = peer; gateway.active = path
        streams = path.map { [$0: 1] } ?? [:]; bleData?.isEstablished = established
        // PUBLISH CONNECTION
    }
    func refreshPublished() { activeClient = gateway.client; activeTransport = gateway.active }
    var meter = Meter(), backgrounded = false, backgroundTraffic: BackgroundTraffic?
    var lastBackgroundTraffic: BackgroundTraffic.Summary?
    private var finishing: TransferFinish?
    func assignIfChanged(_ key: ReferenceWritableKeyPath<Controller,Bool>, _ value: Bool) { self[keyPath:key] = value }
    func read() { sample() }
    // METHODS
}
@main struct Trial {
    @MainActor static func main() {
        let app = UIApplication.shared, controller = Controller(), c = controller.socks.counter
        app.applicationState = .background
        controller.enteredBackground(); controller.enteredBackground()
        precondition(app.issued == 0 && controller.driver.events.count == 1)
        c.value.rx += 1; controller.read()
        c.value.rx += 1; controller.read()
        // A foreground callback can precede SwiftUI's visibility change. Do not count it.
        app.applicationState = .active
        c.value.rx += 10; controller.read()
        controller.returnedToForeground(); controller.returnedToForeground()
        let first = controller.lastBackgroundTraffic!
        precondition(first.readings == 2 && first.progress == 2 && first.videoProgress == 1)
        app.applicationState = .background; c.value.rx += 1
        controller.enteredBackground(); controller.enteredBackground(); precondition(app.issued == 1)
        c.value.rx += 1; controller.read(); c.value.rx += 2; controller.read()
        app.callbacks[0](); app.callbacks[0](); precondition(app.ended == [1])
        app.isProtectedDataAvailable = false
        c.value.tx += 1; controller.read(); c.value.tx += 1; controller.read()
        app.applicationState = .active; controller.returnedToForeground()
        let second = controller.lastBackgroundTraffic!
        precondition(second.readings == 4 && second.progress == 4 && second.videoProgress == 1 && second.protectedProgress == 1)
        app.applicationState = .background; c.value.tx += 1; controller.enteredBackground()
        app.callbacks[0](); precondition(app.ended == [1])
        c.value.totalConnections += 1; c.value.tx += 1; controller.read(); precondition(app.ended == [1,2])
        app.applicationState = .active; controller.returnedToForeground()
        app.deny = true; app.applicationState = .background; c.value.tx += 1; controller.enteredBackground()
        app.applicationState = .active; c.value.rx += 100; controller.returnedToForeground()
        precondition(controller.lastBackgroundTraffic?.readings == 0 && app.ended == [1,2])
        Lane4Diagnostics.run()
        print("PASS production gateway transitions: duplicate, denied, expired, stale expiration, new stream, early foreground callback")
    }
}
