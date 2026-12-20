import Foundation

/// Shared source, separate processes. Only the running gateway app registers a handler.
/// A cold launch, a widget extension process, a retired session, and expired tap all fail closed.
final class GatewayRefreshRegistry: @unchecked Sendable {
    static let shared = GatewayRefreshRegistry()
    typealias Deadline = (@escaping @Sendable () -> Void) -> Void
    private let scheduleDeadline: Deadline
    init(deadline: @escaping Deadline = { timeout in
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }) { scheduleDeadline = deadline }
    private let lock = NSLock()
    private var id: UUID?
    typealias Action = (UUID, UUID, @escaping (Bool) -> Void) -> Bool
    private var action: Action?

    func install(_ id: UUID, action: @escaping Action) {
        lock.lock(); defer { lock.unlock() }
        self.id = id
        self.action = action
    }
    func remove(_ id: UUID?) {
        lock.lock(); defer { lock.unlock() }
        guard id == self.id else { return }
        self.id = nil
        action = nil
    }
    func matches(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.id == id
    }
    private func handler(for id: UUID) -> Action? {
        lock.lock(); defer { lock.unlock() }
        return self.id == id ? action : nil
    }
    @MainActor
    func refresh(_ id: UUID, _ ticket: UUID) async -> Bool {
        guard let action = handler(for: id) else { return false }
        return await withCheckedContinuation { continuation in
            let receipt = GatewayRefreshReceipt { continuation.resume(returning: $0) }
            guard action(id, ticket, { [weak self] submitted in
                receipt.finish(submitted && self?.matches(id) == true)
            }) else {
                receipt.finish(false); return
            }
            // The ActivityKit publisher has no system-render acknowledgment. Bound the wait
            // for its update call; a timeout is never displayed as a successful refresh.
            scheduleDeadline { receipt.finish(false) }
        }
    }
}
