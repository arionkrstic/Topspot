// Replace the OS, path notifications, machine effects and counter source only.
// The adapter's transitions, counter interpretation and PiP update are extracted.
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
public final class ByteCounter {
    public struct Snapshot: Sendable, Equatable {
        var rx: Int64 = 0, tx: Int64 = 0, active = 1, totalConnections = 1
        static let zero = Snapshot(active: 0, totalConnections: 0)
    }
    var value = Snapshot()
    func snapshot() -> Snapshot { value }
    func reset() { value = Snapshot() }
}
// COUNTER MODELS
struct Socks { var counter = ByteCounter(); func start() throws {}; func stop() {} }
final class PublishedTraffic {
    private(set) var value = GatewayTraffic()
    func set(_ value: GatewayTraffic) { self.value = value }
    func update(_ body: (inout GatewayTraffic) -> Void) { body(&value) }
}
final class Activity {
    var rateReadings = 0
    var hasRate = false
    func recordTrafficBaseline(now: TimeInterval) { hasRate = false }
    var last: GatewaySummary?
    func start() {}; func end() {}
    func update(_ summary: GatewaySummary) { last = summary }
    func observeTraffic(down: Double, up: Double, now: TimeInterval) { rateReadings += 1; hasRate = true }
}
enum TraceEvent { case recovery(Int), cellular(Bool), bleFlow(BLEFlowSample) }
struct BLEFlowSample { init(_ metrics: FlowMetrics) {} }
struct FlowMetrics { var queuedDataBytes = 0, oldestQueuedAge: TimeInterval = 0 }
struct FlowGate { func shouldRecord(_ sample: BLEFlowSample, now: TimeInterval) -> Bool { false } }
struct Peripheral { let flowMetrics = FlowMetrics() }
enum PathStatus { case satisfied, unsatisfied }
struct CellularPath { let status: PathStatus }

final class Monitor {
    var showingVideo = true
    var message: String?
    var movie = TrafficMovie()
    var lifetime = Lifetime()
    weak var gateway: Controller?
    var currentConnection: Bool { gateway?.liveConnectionID != nil }
    var pip: StubPiP? = StubPiP()
    var audio = (category: AudioCategory.playback, categoryOptions: [AudioOption.mixWithOthers])
    let surface = Surface()
    var stopCalls = 0
    struct Lifetime { var stopping = false }
    enum AudioCategory { case playback }
    enum AudioOption { case mixWithOthers }
    final class StubPiP { var isPictureInPictureSuspended = false }
    struct Surface { let display = Display() }
    struct Display { let sampleBufferRenderer = Renderer() }
    struct Frame { let cellular: Bool; let samples: Int }
    final class Renderer {
        enum Status { case ready, failed }
        var status = Status.ready, isReadyForMoreMediaData = true
        var last: Frame?
        var flushes = 0
        func flush(removingDisplayedImage: Bool) { last = nil; flushes += 1 }
        func enqueue(_ frame: Frame) { last = frame }
    }
    func stop() { stopCalls += 1; movie.cancelPocket(); movie.end() }
    func tryStart() {}
    func frame(cellular: Bool) -> Frame? { .init(cellular: cellular, samples: movie.samples.count) }
    func read() { tick() }
    // MONITOR METHODS
}
public enum TransportKind: CaseIterable, Sendable { case bluetooth, peerWiFi, usb }
enum GatewaySessionStatus: Equatable {
    case stopped, waitingForClient, authenticating, clientConnected(Int), serving(Int, TransportKind), controlRecovering(Int)
}
enum BluetoothAvailability { case unauthorized, poweredOff, unsupported, unknown, poweredOn }
enum StatusPresentation {
    static func name(_ kind: TransportKind) -> String { String(describing: kind) }
}
final class Channel { var isEstablished = true; var backlogBytes = 0 }
final class Machine {
    var active: TransportKind?, client: Int?
    var controlUp = true
    var status: GatewaySessionStatus {
        guard let client else { return .waitingForClient }
        guard let active else { return .clientConnected(client) }
        return controlUp ? .serving(client, active) : .controlRecovering(client)
    }
    var recommendedSampleInterval: TimeInterval = 1
    enum Event { case background, foreground, usbAttachment(Bool), userStart, userStop, cellularChanged(Bool) }
    var onPost: ((Event) -> Void)?
    var events: [Event] = []
    func post(_ event: Event) { events.append(event); onPost?(event) }
    func canFinishTransfer(openConnections: Int, newConnections: Int, progressing: Bool) -> Bool {
        openConnections > 0 && newConnections == 0 && progressing
    }
    func sampleDemand(bytesFromInternet: Int64, bluetoothQueue: () -> (bytes: Int, oldestAge: TimeInterval)) -> Bool { false }
    func sampleInterval(unattended: TimeInterval) -> TimeInterval { 1 }
}
final class Controller {
    let socks = Socks(), driver = Machine(), gateway = Machine(), trafficMonitor: Monitor? = Monitor()
    var running = true, activeClient: Int?, activeTransport: TransportKind?, awaitingTrafficAfterReturn = false
    var liveConnectionID: UUID?, connectionAtDeparture: UUID?, transferProgress = RelayProgressWindow()
    var streams: [TransportKind:Int] = [:], bleData: Channel? = Channel()
    let traffic = PublishedTraffic(), activity = Activity()
    static let recovery = 0
    static let unattendedSampleInterval: TimeInterval = 30
    var identity: Int? = 1, secure: Int?, bluetoothCentral: UUID?, quarantined = false
    var cellularAvailable = true
    var peripheral = Peripheral(), bleFlowGate = FlowGate(), now: TimeInterval = 1
    var sampler: Int? = 1
    var samplerInterval: TimeInterval = 1
    func record(_ event: TraceEvent) {}
    func startSampler(every interval: TimeInterval) { samplerInterval = interval }
    func stopSampling() {}; func startSampling() {}; func endMux() {}; func beginControlSession() {}
    func close(_ path: TransportKind) { streams[path] = nil }
    init() {
        trafficMonitor?.gateway = self
        driver.onPost = { [weak self] event in
            if case .userStop = event { self?.transition(peer: nil, path: nil) }
            if case .cellularChanged = event { self?.publishConnection() }
        }
        transition(peer: 1, path: .peerWiFi)
    }
    func transition(peer: Int?, path: TransportKind?, established: Bool = true) {
        gateway.client = peer; gateway.active = path
        streams = path.map { [$0: 1] } ?? [:]; bleData?.isEstablished = established
        publishConnection()
    }
    func setControl(up: Bool) {
        gateway.controlUp = up
        publishConnection()
    }
    func setCellular(available: Bool) {
        let path = CellularPath(status: available ? .satisfied : .unsatisfied)
        // CELLULAR CALLBACK
    }
    func publishConnection() {
        // PUBLISH CONNECTION
        followClient()
        activity.update(summary())
    }
    func refreshPublished() { activeClient = gateway.client; activeTransport = gateway.active }
    var backgrounded = false, backgroundTraffic: BackgroundTraffic?
    var lastBackgroundTraffic: BackgroundTraffic.Summary?
    private var finishing: TransferFinish?
    func assignIfChanged(_ key: ReferenceWritableKeyPath<Controller,Bool>, _ value: Bool) { self[keyPath:key] = value }
    var trafficObservationTime = ContinuousClock.now
    func read(after elapsed: Duration = .seconds(1)) {
        trafficObservationTime += elapsed
        sample()
    }
    func observedRates() -> GatewayTraffic.Rates? { traffic.value.rates }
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
        RateScope.run()
        print("PASS production gateway transitions: duplicate, denied, expired, stale expiration, new stream, early foreground callback")
    }
}
