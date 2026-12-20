#if os(iOS)
import AppIntents
import Foundation

/// Shared source, separate processes. Only the running gateway app registers a handler.
/// A cold launch, a widget extension process, a retired session, and expired tap all fail closed.
final class GatewayRefreshRegistry: @unchecked Sendable {
    static let shared = GatewayRefreshRegistry()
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
            guard action(id, ticket, { receipt.finish($0) }) else {
                receipt.finish(false); return
            }
            // The ActivityKit publisher has no system-render acknowledgment. Bound the wait
            // for its update call; a timeout is never displayed as a successful refresh.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { receipt.finish(false) }
        }
    }
}

struct RefreshGatewayStatus: LiveActivityIntent {
    static var title: LocalizedStringResource = "Refresh Topspot status"
    static var description = IntentDescription("Read the current state of this running gateway. Does not connect or reconnect a device.")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    static var isDiscoverable: Bool { false }
    @Parameter(title: "Session") var session: String
    @Parameter(title: "Observation") var ticket: String

    init() {}
    init(session: UUID, ticket: UUID) {
        self.session = session.uuidString
        self.ticket = ticket.uuidString
    }
    @MainActor
    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: session), let observation = UUID(uuidString: ticket),
              await GatewayRefreshRegistry.shared.refresh(id, observation) else {
            throw RefreshUnavailable()
        }
        // A return is never a relay or Internet confirmation. Widget text is driven solely by
        // the snapshot produced by GatewayController in response to this request.
        return .result()
    }

    struct RefreshUnavailable: LocalizedError {
        var errorDescription: String? { "This status changed or expired. Open Topspot for the current session." }
    }
}
#endif
