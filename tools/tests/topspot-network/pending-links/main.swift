import Foundation

// A manually stepped stand-in for only the clock and callbacks. No sockets or authentication.
struct DispatchTime: Comparable {
    static var seconds: Double = 0
    let value: Double
    static func now() -> Self { Self(value: seconds) }
    static func + (lhs: Self, rhs: TimeInterval) -> Self { Self(value: lhs.value + rhs) }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

final class DispatchQueue {
    var timers: [(DispatchTime, () -> Void)] = []
    func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) {
        timers.append((deadline, execute))
    }

    func drain() {
        let due = timers.filter { $0.0 <= .now() }
        timers.removeAll { $0.0 <= .now() }
        for (_, run) in due { run() }
    }
}

struct NWError: Error {}
enum DataLinkError: Error { case readyTimedOut }

final class SecureConnection {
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

testLateReady(at: 106)
testLateReady(at: 106.125)
testTimelyReadyAndKeyReuse()
testTimerFirst()
testNoPendingTimeoutForDialer()
print("5 pending-link scenarios; \(failures) failed assertions")
exit(failures == 0 ? 0 : 1)
