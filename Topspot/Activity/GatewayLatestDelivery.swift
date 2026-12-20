import Foundation

/// Main-queue-confined output mailbox. One request in ActivityKit and at most one
/// waiting: if the OS stalls, rapid state changes cannot build an unbounded task list.
/// A superseded tap gets no acknowledgment for an observation that never left the app.
final class GatewayLatestDelivery<Value> {
    typealias Receipt = (Bool) -> Void
    typealias Send = (Value, @escaping (Bool) -> Void) -> Void
    private let send: Send
    private var active: (id: UUID, receipt: Receipt?)?
    private var queued: (value: Value, receipt: Receipt?)?
    private var retired = false

    init(send: @escaping Send) { self.send = send }

    func offer(_ value: Value, receipt: Receipt? = nil) {
        guard !retired else { receipt?(false); return }
        if active != nil {
            let superseded = queued?.receipt
            queued = (value, receipt)
            superseded?(false)
        } else { start(value, receipt) }
    }

    func retire() {
        guard !retired else { return }
        retired = true
        let first = active?.receipt, last = queued?.receipt
        active = nil; queued = nil
        first?(false); last?(false)
    }

    private func start(_ value: Value, _ receipt: Receipt?) {
        let id = UUID()
        active = (id, receipt)
        send(value) { [weak self] submitted in self?.finished(id, submitted: submitted) }
    }

    private func finished(_ id: UUID, submitted: Bool) {
        guard let old = active, old.id == id, !retired else { return }
        let next = queued
        active = nil; queued = nil
        // Detach the currently queued item before invoking callbacks; they can re-enter.
        if let next { start(next.value, next.receipt) }
        old.receipt?(submitted)
    }
}

/// Gate a bounded response from the app. Calling the completion after timeout or twice
/// is harmless. The value means snapshot delivered to ActivityKit, not drawn by the OS.
final class GatewayRefreshReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ((Bool) -> Void)?
    init(_ reply: @escaping (Bool) -> Void) { self.reply = reply }
    func finish(_ value: Bool) {
        lock.lock()
        let once = reply; reply = nil
        lock.unlock()
        once?(value)
    }
}
