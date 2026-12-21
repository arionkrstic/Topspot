import Foundation

// A manually stepped stand-in for only the clock and callbacks. No sockets or authentication.
struct DispatchTime: Comparable {
    static var seconds: Double = 0
    let value: Double
    static func now() -> Self { Self(value: seconds) }
    static func + (lhs: Self, rhs: TimeInterval) -> Self { Self(value: lhs.value + rhs) }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

public final class DispatchQueue {
    var totalScheduled = 0
    var work: [(DispatchTime, DispatchWorkItem)] = []
    func asyncAfter(deadline: DispatchTime, execute: DispatchWorkItem) {
        totalScheduled += 1
        work.append((deadline, execute))
    }
    var timers: [(DispatchTime, () -> Void)] = []
    func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) {
        timers.append((deadline, execute))
    }

    func drain() {
        let due = timers.filter { $0.0 <= .now() }
        timers.removeAll { $0.0 <= .now() }
        for (_, run) in due { run() }
        let ready = work.filter { $0.0 <= .now() }
        work.removeAll { $0.0 <= .now() }
        for (_, item) in ready { item.perform() }
    }
}

struct NWError: Error {}
enum DataLinkError: Error { case readyTimedOut }

// Inert Bonjour and socket shells: these only deliver the same event shapes
// to the production dialer. They never create a radio connection or authorize a path.
struct NWInterface: Hashable { let name: String }
struct NWEndpoint: Hashable {
    let name: String
    static func service(name: String, type: String, domain: String, interface: NWInterface?) -> Self {
        Self(name: "\(name).\(type).\(domain)")
    }
}
struct NWConnection { let to: NWEndpoint; let using: Bool }
public struct SecureStreamSession {}
enum PeerDiscoveryTag { static func tag(sessionHash: Data) -> String { "fixture" } }
enum NonPeerInterfaces {
    static func read(queue: DispatchQueue, completion: ([NWInterface]) -> Void) { completion([]) }
}
enum TopspotBonjour {
    static let serviceType = "_fixture._tcp", tagKey = "tag"
    static func parameters(prohibiting: [NWInterface], requiring: NWInterface? = nil) -> Bool { true }
}
final class NWBrowser {
    enum Descriptor { case bonjourWithTXTRecord(type: String, domain: String?) }
    enum Meta: Hashable { case bonjour([String: String]); case none }
    enum State { case failed(NWError); case waiting }
    struct Result: Hashable { let endpoint: NWEndpoint; let interfaces: [NWInterface]; let metadata: Meta }
    static weak var current: NWBrowser?
    var browseResultsChangedHandler: ((Set<Result>, Set<Result>) -> Void)?
    var stateUpdateHandler: ((State) -> Void)?
    init(for descriptor: Descriptor, using: Bool) {}
    func start(queue: DispatchQueue) { Self.current = self }
    func cancel() {}
    func show(_ ids: String...) {
        let results = ids.map { Result(endpoint: .init(name: $0), interfaces: [.init(name: "awdl0")],
                                      metadata: .bonjour(["tag": "fixture"])) }
        browseResultsChangedHandler?(Set(results), [])
    }
}
public final class SecureConnection {
    static var opened: [String] = []
    static weak var last: SecureConnection?
    init() {}
    init(connection: NWConnection, session: SecureStreamSession, queue: DispatchQueue) {
        Self.opened.append(connection.to.name)
        Self.last = self
    }
    var onEvent: ((PeerWiFiLinkEvent) -> Void)?
    var cancellations = 0
    func start() {}
    func cancel() {
        cancellations += 1
        onEvent = nil
    }
    func emit(_ event: PeerWiFiLinkEvent) { onEvent?(event) }
}

private var failures = 0
private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        print("FAIL: " + message)
    }
}

private func report<T: Hashable>(_ end: PendingLinks<T>.End, for _: T) -> String {
    switch end {
    case .ready: return "ready"
    case .failed(let failure, _): return failure.rawValue
    }
}

private func testLateReady(at second: TimeInterval) {
    DispatchTime.seconds = 100
    let queue = DispatchQueue()
    let pending = PendingLinks<Int>(queue: queue)
    let expired = SecureConnection()
    let healthy = SecureConnection()
    var events: [String] = []
    pending.start(expired, as: 1, timeout: 6) { _, end in events.append(report(end, for: 1)) }
    DispatchTime.seconds = 103
    pending.start(healthy, as: 2, timeout: 6) { _, end in events.append(report(end, for: 2)) }

    DispatchTime.seconds = second
    expired.emit(.ready) // The ready callback was serviced before the already-due timer.
    queue.drain()
    expect(events == ["timedOut"], "past the cutoff, only the existing timeout event is allowed")
    expect(expired.cancellations == 1, "late socket canceled exactly once")
    expect(pending.count == 1 && healthy.cancellations == 0, "different in-flight socket untouched")

    DispatchTime.seconds = 108
    healthy.emit(.ready)
    DispatchTime.seconds = 120
    queue.drain()
    expect(events == ["timedOut", "ready"], "healthy in-flight candidate can still bind")
    expect(healthy.cancellations == 0, "its old slot timer does not touch an admitted socket")
}

private func testTimelyReadyAndKeyReuse() {
    DispatchTime.seconds = 100
    let queue = DispatchQueue()
    let pending = PendingLinks<Int>(queue: queue)
    let original = SecureConnection()
    let replacement = SecureConnection()
    var events: [String] = []
    pending.start(original, as: 1, timeout: 6) { _, end in events.append(report(end, for: 1)) }
    let staleCallback = original.onEvent

    DispatchTime.seconds = 105.999
    original.emit(.ready)
    pending.start(replacement, as: 1, timeout: 6) { _, end in events.append(report(end, for: 1)) }
    DispatchTime.seconds = 106
    staleCallback?(.ready)
    queue.drain()
    expect(events == ["ready"], "timely original binds; stale callback for reused key does not")
    expect(pending.count == 1 && original.cancellations == 0 && replacement.cancellations == 0,
           "old timer neither cancels admitted original nor replacement")
}

private func testTimerFirst() {
    DispatchTime.seconds = 100
    let queue = DispatchQueue()
    let pending = PendingLinks<Int>(queue: queue)
    let link = SecureConnection()
    var events: [String] = []
    pending.start(link, as: 1, timeout: 6) { _, end in events.append(report(end, for: 1)) }
    let lateCallback = link.onEvent
    DispatchTime.seconds = 106
    queue.drain()
    lateCallback?(.ready)
    expect(events == ["timedOut"] && link.cancellations == 1 && pending.count == 0, "timer-first reports exactly once")
}

private func testNoPendingTimeoutForDialer() {
    DispatchTime.seconds = 100
    let queue = DispatchQueue()
    let pending = PendingLinks<Int>(queue: queue)
    let link = SecureConnection()
    var events: [String] = []
    pending.start(link, as: 1) { _, end in events.append(report(end, for: 1)) }
    DispatchTime.seconds = 1000
    queue.drain()
    link.emit(.ready)
    expect(events == ["ready"] && queue.timers.isEmpty, "dialer retains its separate candidate budget")
}

private func testDiscoveryWakeCoalescing() {
    DispatchTime.seconds = 0
    let queue = DispatchQueue()
    let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
    var exhausted = 0
    dialer.onExhausted = { _ in exhausted += 1 }
    SecureConnection.opened = []
    dialer.start(sessionHash: Data(), configuration: .init(maximumConcurrent: 1)) { SecureStreamSession() }
    guard let browser = NWBrowser.current else { return expect(false, "browser did not start") }
    for _ in 0..<1000 { browser.show() }
    expect(queue.totalScheduled == 1, "unchanged discovery snapshots should retain just one deadline")
    print("Timer submissions after one start and 1000 duplicate snapshots: \(queue.totalScheduled)")
    browser.show("first")
    expect(SecureConnection.opened == ["first"], "first advertisement dials through the adapter")
    expect(queue.totalScheduled == 2, "dial timeout replaces the discovery deadline")
    DispatchTime.seconds = 1
    SecureConnection.last?.emit(.closed(nil))
    DispatchTime.seconds = 1.25
    browser.show("first", "second")
    expect(SecureConnection.opened == ["first", "second"], "untried target takes the open slot")
    expect(queue.work.last?.0.value == 7.25, "no wake for first's retry while second owns the only slot")
    DispatchTime.seconds = 1.75
    SecureConnection.last?.emit(.closed(nil))
    expect(queue.work.last?.0.value == 2, "early slot release restores the first retry deadline")
    DispatchTime.seconds = 2
    queue.drain()
    expect(SecureConnection.opened == ["first", "second", "first"], "retry runs once at its original deadline")
    dialer.stop()
    DispatchTime.seconds = 99
    queue.drain()
    expect(exhausted == 0 && SecureConnection.opened.count == 3, "stop cancels every future effect")
}

private func testLateDiscoverySnapshotsDoNotRetireBoundLink() {
    DispatchTime.seconds = 0
    let queue = DispatchQueue()
    let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
    var adopted: SecureConnection?
    var exhausted = 0
    var rejected: [ObservedPath] = []
    var delivered = Data()
    dialer.onBound = {
        expect(adopted == nil, "once adopted, no further advertisement may replace it")
        adopted = $0
        $0.onEvent = { if case .data(let bytes) = $0 { delivered += bytes } }
    }
    dialer.onExhausted = { _ in exhausted += 1 }
    dialer.onAttemptFailed = { _, path in if let path { rejected.append(path) } }
    SecureConnection.opened = []
    dialer.start(sessionHash: Data(), configuration: .init(maximumConcurrent: 1)) { SecureStreamSession() }
    guard let browser = NWBrowser.current,
          let queuedSnapshot = browser.browseResultsChangedHandler,
          let queuedState = browser.stateUpdateHandler else { return expect(false, "browser did not start") }
    browser.show("first")
    guard let candidate = SecureConnection.last else { return expect(false, "candidate not offered") }
    DispatchTime.seconds = 1
    candidate.emit(.pathRejected(.unknown))
    browser.show("replacement")
    guard let replacement = SecureConnection.last,
          replacement !== candidate else { return expect(false, "unverified path remained the candidate") }
    DispatchTime.seconds = 1.5
    replacement.emit(.ready)

    for index in 0..<1000 {
        let adv = NWBrowser.Result(endpoint: .init(name: "later"),
                                   interfaces: [.init(name: index % 2 == 0 ? "awdl0" : "en0")],
                                   metadata: .bonjour(["tag": "fixture"]))
        queuedSnapshot([adv], [])
        if index % 9 == 0 { queuedState(.failed(NWError())) }
        replacement.emit(.data(Data([UInt8(truncatingIfNeeded: index)])))
    }
    DispatchTime.seconds = 31
    queue.drain()
    expect(rejected == [.unknown], "the uncertain path was rejected, not admitted")
    expect(adopted === replacement && replacement.cancellations == 0 && exhausted == 0,
           "queued discovery events and timers must not affect an owned link")
    expect(SecureConnection.opened == ["first", "replacement"], "no post-bind dial")
    expect(delivered == Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) }),
           "adopted connection's event stream is uninterrupted")
}

private func testSpentBudgetDoesNotWakeForRetries() {
    var search = PeerCandidates<Int>(configuration: .init(maximumAttempts: 2), startedAt: 0)
    search.update([1, 2].map { PeerAdvertisement(id: $0, interfaceName: "awdl0") }, now: 0)
    expect(search.next(now: 0) == .dial(1) && search.next(now: 0) == .dial(2), "both attempts start")
    search.failed(1, .connectionFailed, now: 1)
    expect(search.next(now: 1) == .wait(until: 6), "spent budget can only wake for a live attempt or deadline")
    expect(search.next(now: 6) == .abandon(2) && search.next(now: 6) == .exhausted(.attempts),
           "normal timeout and budget exhaustion remain unchanged")
}

private func testSilentBrowse() {
    DispatchTime.seconds = 0
    let q = DispatchQueue()
    let d = PeerWiFiDialer(queue: q, clock: { DispatchTime.seconds })
    SecureConnection.opened = []
    var bound = 0
    d.onBound = { _ in bound += 1 }
    d.start(sessionHash: Data()) { SecureStreamSession() }
    DispatchTime.seconds = 2
    q.drain()
    expect(SecureConnection.opened == ["ts-fixture._fixture._tcp.local."], "silent browse must resolve the session instance")
    expect(bound == 0, "resolution alone cannot bind")
    SecureConnection.last?.emit(.ready)
    expect(bound == 1, "bound fallback handed off once")
    d.stop()
    SecureConnection.opened = []
    d.start(sessionHash: Data()) { SecureStreamSession() }
    d.stop()
    DispatchTime.seconds = 5
    q.drain()
    expect(SecureConnection.opened.isEmpty, "no direct lookup after stop")
}
testSilentBrowse()
testDiscoveryWakeCoalescing()
testLateDiscoverySnapshotsDoNotRetireBoundLink()
testSpentBudgetDoesNotWakeForRetries()
testLateReady(at: 106)
testLateReady(at: 106.125)
testTimelyReadyAndKeyReuse()
testTimerFirst()
testNoPendingTimeoutForDialer()
print("9 peer timer and pending-link scenarios; \(failures) failed assertions")
exit(failures == 0 ? 0 : 1)
