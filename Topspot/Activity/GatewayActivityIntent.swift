#if os(iOS)
import AppIntents
import Foundation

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
