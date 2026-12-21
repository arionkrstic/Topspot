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
struct NWConnection { let to: NWEndpoint; let using: String? }
public struct SecureStreamSession {}
enum PeerDiscoveryTag { static func tag(sessionHash: Data) -> String { "fixture" } }
enum NonPeerInterfaces {
    static func read(queue: DispatchQueue, completion: ([NWInterface]) -> Void) { completion([]) }
}
enum TopspotBonjour {
    static let serviceType = "_fixture._tcp", tagKey = "tag"
    static func parameters(prohibiting: [NWInterface], requiring: NWInterface? = nil) -> String? { requiring?.name }
}
final class NWBrowser {
    enum Descriptor { case bonjourWithTXTRecord(type: String, domain: String?) }
    enum Meta: Hashable { case bonjour([String: String]); case none }
    enum State { case failed(NWError); case waiting }
    struct Result: Hashable { let endpoint: NWEndpoint; let interfaces: [NWInterface]; let metadata: Meta }
    static weak var current: NWBrowser?
    var browseResultsChangedHandler: ((Set<Result>, Set<Result>) -> Void)?
    var stateUpdateHandler: ((State) -> Void)?
    var cancellations = 0
    var onCancel: (() -> Void)?
    init(for descriptor: Descriptor, using: String?) {}
    func start(queue: DispatchQueue) { Self.current = self }
    func cancel() {
        cancellations += 1
        onCancel?()
    }
    func show(_ ids: String...) {
        let results = ids.map { Result(endpoint: .init(name: $0), interfaces: [.init(name: "awdl0")],
                                      metadata: .bonjour(["tag": "fixture"])) }
        browseResultsChangedHandler?(Set(results), [])
    }
}
public final class SecureConnection {
    static var opened: [String] = []
    static var pinned: [String: String] = [:]
    static weak var last: SecureConnection?
    private var stopped = false
    private var heldBrowser: NWBrowser?
    init() {}
    init(connection: NWConnection, session: SecureStreamSession, queue: DispatchQueue) {
        Self.opened.append(connection.to.name)
        Self.pinned[connection.to.name] = connection.using ?? "<none>"
        Self.last = self
    }
    var onEvent: ((PeerWiFiLinkEvent) -> Void)?
    var cancellations = 0
    func start() {}
    func holdDiscovery(_ browser: NWBrowser) {
        browser.browseResultsChangedHandler = nil
        browser.stateUpdateHandler = nil
        guard !stopped else {
            browser.cancel()
            return
        }
        guard heldBrowser !== browser else { return }
        let previous = heldBrowser
        heldBrowser = browser
        previous?.cancel()
    }
    private func releaseDiscovery() {
        let browser = heldBrowser
        heldBrowser = nil
        browser?.cancel()
    }
    func close(_ error: Error? = nil) {
        guard !stopped else { return }
        stopped = true
        let report = onEvent
        onEvent = nil
        releaseDiscovery()
        report?(.closed(error))
    }
    func cancel() {
        cancellations += 1
        guard !stopped else { return }
        stopped = true
        onEvent = nil
        releaseDiscovery()
    }
    func rejectPath(_ path: ObservedPath) {
        guard !stopped else { return }
        stopped = true
        let report = onEvent
        onEvent = nil
        releaseDiscovery()
        report?(.pathRejected(path))
    }
    func emit(_ event: PeerWiFiLinkEvent) { onEvent?(event) }
    deinit { heldBrowser?.cancel() }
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
private func testBrowserHeldUntilLinkCloses() {
    DispatchTime.seconds = 0
    let queue = DispatchQueue()
    let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
    var bound: [SecureConnection] = []
    var exhausted = 0
    dialer.onBound = { bound.append($0) }
    dialer.onExhausted = { _ in exhausted += 1 }
    SecureConnection.opened = []
    SecureConnection.pinned = [:]
    dialer.start(sessionHash: Data(), configuration: .init(maximumConcurrent: 2)) { SecureStreamSession() }

    weak var firstBrowser: NWBrowser?
    var firstCancels = 0
    var queuedResults: ((Set<NWBrowser.Result>, Set<NWBrowser.Result>) -> Void)?
    var queuedState: ((NWBrowser.State) -> Void)?
    var first: SecureConnection?
    var second: SecureConnection?
    var staleSecondEvent: ((PeerWiFiLinkEvent) -> Void)?
    do {
        guard let browser = NWBrowser.current else { return expect(false, "browser did not start") }
        firstBrowser = browser
        browser.onCancel = { firstCancels += 1 }
        queuedResults = browser.browseResultsChangedHandler
        queuedState = browser.stateUpdateHandler
        browser.show("first")
        guard let firstLink = SecureConnection.last else { return expect(false, "first candidate missing") }
        first = firstLink
        browser.show("first", "second")
        guard let secondLink = SecureConnection.last, secondLink !== firstLink else {
            return expect(false, "second candidate missing")
        }
        second = secondLink
        staleSecondEvent = secondLink.onEvent
    }

    expect(SecureConnection.opened == ["first", "second"], "both peer candidates dial")
    expect(SecureConnection.pinned["first"] == "awdl0" && SecureConnection.pinned["second"] == "awdl0",
           "original peer interface pin preserved")
    first?.emit(.ready)
    expect(bound.count == 1 && bound[0] === first, "only the winning link binds")
    expect(second?.cancellations == 1, "competing dial cancelled on handoff")
    expect(firstCancels == 0, "browser must stay alive for the accepted peer link")
    expect(firstBrowser != nil && firstBrowser?.browseResultsChangedHandler == nil
           && firstBrowser?.stateUpdateHandler == nil,
           "held browser handlers must be detached on handoff")

    let staleAdv = NWBrowser.Result(endpoint: .init(name: "stale"), interfaces: [.init(name: "awdl0")],
                                    metadata: .bonjour(["tag": "fixture"]))
    queuedResults?([staleAdv], [])
    queuedState?(.failed(NWError()))
    staleSecondEvent?(.ready)
    DispatchTime.seconds = 99
    queue.drain()
    expect(bound.count == 1 && exhausted == 0, "stale callbacks and wakeups cannot rebind or exhaust")
    expect(SecureConnection.opened == ["first", "second"], "no post-handoff dial or wakeup")
    expect(firstCancels == 0, "stale callbacks must not cancel held browser")

    dialer.stop()
    expect(firstCancels == 0, "stopping dialer after handoff must not cancel accepted link browser")

    dialer.start(sessionHash: Data()) { SecureStreamSession() }
    weak var secondBrowser: NWBrowser?
    var secondCancels = 0
    do {
        guard let browser = NWBrowser.current else { return expect(false, "replacement browser did not start") }
        secondBrowser = browser
        browser.onCancel = { secondCancels += 1 }
    }
    expect(secondBrowser != nil && secondBrowser !== firstBrowser, "new dialer run creates its own browser")
    queuedResults?([staleAdv], [])
    queuedState?(.failed(NWError()))
    expect(secondCancels == 0 && exhausted == 0 && SecureConnection.opened == ["first", "second"],
           "stale callbacks from held browser cannot affect a later dialer run")
    dialer.stop()
    expect(secondCancels == 1 && secondBrowser == nil, "stopped replacement browser cancelled and released")
    expect(firstCancels == 0, "new run stop must not cancel earlier accepted link browser")

    var sawClosed = false
    first?.onEvent = { event in
        if case .closed = event {
            sawClosed = true
            expect(firstCancels == 1 && firstBrowser == nil, "held browser cancelled and released before close event")
        }
    }
    first?.close()
    expect(sawClosed && firstCancels == 1 && firstBrowser == nil, "close cancels held browser once without leak")
    first?.close()
    first?.cancel()
    first?.rejectPath(.unknown)
    let extra = NWBrowser(for: .bonjourWithTXTRecord(type: "_fixture._tcp", domain: nil), using: nil)
    var extraCancels = 0
    extra.onCancel = { extraCancels += 1 }
    first?.holdDiscovery(extra)
    expect(firstCancels == 1 && extraCancels == 1, "stopped link refuses reentry and cancels extra browser once")
    bound.removeAll()
    first = nil
    second = nil
    expect(firstBrowser == nil, "no retained browser after teardown")
}

private func testBrowserReleasedOnUnadoptedLinkAndTeardownPaths() {
    // (a) No onBound handler: cancel browser and unadopted link immediately.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        weak var weakLink: SecureConnection?
        do {
            dialer.start(sessionHash: Data()) { SecureStreamSession() }
            guard let browser = NWBrowser.current else { return expect(false, "unadopted browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("unadopted")
            guard let link = SecureConnection.last else { return expect(false, "unadopted link missing") }
            weakLink = link
            link.emit(.ready)
            expect(link.cancellations == 1, "link without onBound must be cancelled")
            expect(cancels == 1, "browser without onBound cancelled once")
            expect(browser.browseResultsChangedHandler == nil && browser.stateUpdateHandler == nil,
                   "handlers cleared when onBound is nil")
        }
        expect(weakBrowser == nil && weakLink == nil, "browser and unadopted link released")
    }

    // (b) onBound rejects and cancels the link synchronously (duplicate-adopt path).
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        dialer.onBound = { rejected in
            expect(cancels == 0, "browser remains alive during handoff until rejection")
            rejected.cancel()
            expect(cancels == 1 && weakBrowser == nil, "rejected handoff cancels and releases browser once")
            expect(rejected.cancellations == 1, "rejected handoff link cancelled once")
        }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "rejected-adopt browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("rejected-adopt")
        }
        SecureConnection.last?.emit(.ready)
        expect(cancels == 1 && weakBrowser == nil, "rejected handoff leaves no live browser")
    }

    // (c) onBound silently drops the link without close() or cancel().
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        dialer.onBound = { _ in
            expect(cancels == 0, "browser remains alive during handoff before drop")
        }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "dropped-link browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("dropped")
        }
        weak var weakLink = SecureConnection.last
        do { SecureConnection.last?.emit(.ready) }
        expect(cancels == 1 && weakBrowser == nil && weakLink == nil,
               "unadopted dropped link cancels and releases browser on deinit")
    }

    // (d) cancel() after adoption cancels held browser exactly once.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var adopted: SecureConnection?
        dialer.onBound = { adopted = $0 }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "cancel-path browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("cancel-path")
        }
        SecureConnection.last?.emit(.ready)
        expect(adopted != nil && cancels == 0, "browser stays alive until adopted link cancels")
        adopted?.cancel()
        expect(cancels == 1 && weakBrowser == nil && adopted?.cancellations == 1,
               "adopted link cancel releases held browser once")
        adopted?.cancel()
        expect(cancels == 1, "repeat cancel does not double-cancel browser")
    }

    // (e) pathRejected after adoption cancels held browser before reporting.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var adopted: SecureConnection?
        var sawRejected = false
        dialer.onBound = { link in
            adopted = link
            link.onEvent = { event in
                if case .pathRejected(.unknown) = event {
                    sawRejected = true
                    expect(cancels == 1 && weakBrowser == nil,
                           "path rejection cancels held browser before notifying owner")
                }
            }
        }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "path-reject browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("path-reject")
        }
        SecureConnection.last?.emit(.ready)
        expect(adopted != nil && cancels == 0, "browser stays alive until path rejection")
        adopted?.rejectPath(.unknown)
        adopted?.close()
        expect(sawRejected && cancels == 1 && weakBrowser == nil,
               "path rejection releases held browser exactly once")
    }
}

private func testBrowserReleasedOnFailedOrStoppedDiscovery() {
    // 1. Browser fails while a dial is in flight: cancelled once immediately; in-flight link still binds.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var bound: [SecureConnection] = []
        var exhausted = 0
        dialer.onBound = { bound.append($0) }
        dialer.onExhausted = { _ in exhausted += 1 }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "inflight-fail browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("inflight")
            browser.stateUpdateHandler?(.failed(NWError()))
            expect(browser.browseResultsChangedHandler == nil && browser.stateUpdateHandler == nil,
                   "failed discovery detaches handlers")
        }
        expect(cancels == 1 && weakBrowser == nil && exhausted == 0,
               "failed discovery cancels browser once while in-flight dial continues")
        SecureConnection.last?.emit(.ready)
        expect(bound.count == 1 && cancels == 1, "in-flight link binds without re-cancelling failed browser")
        bound.removeAll()
        expect(cancels == 1, "closing link after failed discovery does not double-cancel browser")
    }

    // 2. Browser fails with no dial in flight: cancelled once and search exhausts.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var exhausted: [PeerCandidateExhaustion] = []
        dialer.onExhausted = { exhausted.append($0) }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "idle-fail browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.stateUpdateHandler?(.failed(NWError()))
        }
        expect(exhausted == [.discoveryUnavailable] && cancels == 1 && weakBrowser == nil,
               "idle discovery failure exhausts and cancels browser once")
    }

    // 3. Discovery stopped by spent attempt budget: cancelled once; final in-flight link still binds.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var bound: [SecureConnection] = []
        dialer.onBound = { bound.append($0) }
        dialer.start(sessionHash: Data(), configuration: .init(maximumAttempts: 1)) { SecureStreamSession() }
        do {
            guard let browser = NWBrowser.current else { return expect(false, "spent-budget browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("only")
        }
        expect(cancels == 1 && weakBrowser == nil, "spent attempt budget cancels browser once")
        DispatchTime.seconds = 1
        SecureConnection.last?.emit(.ready)
        expect(bound.count == 1 && cancels == 1, "final attempt binds without double-cancelling browser")
        bound.removeAll()
        expect(cancels == 1, "closing final link does not double-cancel browser")
    }

    // 4. dialer.stop() before bind cancels pending attempt and browser once; late ready cannot bind.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var bound = 0
        dialer.onBound = { _ in bound += 1 }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        var pending: SecureConnection?
        var staleReady: ((PeerWiFiLinkEvent) -> Void)?
        do {
            guard let browser = NWBrowser.current else { return expect(false, "stop-before-bind browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("pending")
            pending = SecureConnection.last
            staleReady = pending?.onEvent
        }
        dialer.stop()
        staleReady?(.ready)
        expect(pending?.cancellations == 1 && cancels == 1 && weakBrowser == nil && bound == 0,
               "stop before bind cancels attempt and browser once and rejects late ready")
    }

    // 5. Ready arriving at overall deadline cancels link and browser once without binding.
    do {
        DispatchTime.seconds = 0
        let queue = DispatchQueue()
        let dialer = PeerWiFiDialer(queue: queue, clock: { DispatchTime.seconds })
        weak var weakBrowser: NWBrowser?
        var cancels = 0
        var bound = 0
        var exhausted: [PeerCandidateExhaustion] = []
        dialer.onBound = { _ in bound += 1 }
        dialer.onExhausted = { exhausted.append($0) }
        dialer.start(sessionHash: Data()) { SecureStreamSession() }
        var late: SecureConnection?
        do {
            guard let browser = NWBrowser.current else { return expect(false, "deadline browser missing") }
            weakBrowser = browser
            browser.onCancel = { cancels += 1 }
            browser.show("late")
            late = SecureConnection.last
        }
        DispatchTime.seconds = 30
        late?.emit(.ready)
        expect(bound == 0 && late?.cancellations == 1 && exhausted == [.deadline],
               "expired ready cannot bind")
        expect(cancels == 1 && weakBrowser == nil, "deadline exhaustion cancels browser once")
    }
}

testBrowserHeldUntilLinkCloses()
testBrowserReleasedOnUnadoptedLinkAndTeardownPaths()
testBrowserReleasedOnFailedOrStoppedDiscovery()
testSilentBrowse()
testDiscoveryWakeCoalescing()
testLateDiscoverySnapshotsDoNotRetireBoundLink()
testSpentBudgetDoesNotWakeForRetries()
testLateReady(at: 106)
testLateReady(at: 106.125)
testTimelyReadyAndKeyReuse()
testTimerFirst()
testNoPendingTimeoutForDialer()
print("12 peer timer and pending-link scenarios; \(failures) failed assertions")
exit(failures == 0 ? 0 : 1)
