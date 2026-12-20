// ActivityKit is deliberately replaced by a synchronous recorder. The production
// app still owns the asynchronous MainActor submission, coalescing and generation.
import Foundation
import TopspotCore

protocol ActivityAttributes { associatedtype ContentState }
struct ActivityAuthorizationInfo { var areActivitiesEnabled: Bool { true } }
enum ActivityState { case active, ended, dismissed }
enum ActivityUIDismissalPolicy { case immediate }
struct ActivityContent<State> { let state: State; let staleDate: Date? }
private var submitted: [GatewayActivityAttributes.ContentState] = []
private var onCurrent: (() -> Void)?
final class Activity<A: ActivityAttributes> {
    let id = UUID().uuidString
    var activityState = ActivityState.active
    static var activities: [Activity<A>] { [] }
    static func request(attributes: A, content: ActivityContent<A.ContentState>) throws -> Activity<A> { Activity() }
    @MainActor func update(_ content: ActivityContent<A.ContentState>) async {
        guard let state = content.state as? GatewayActivityAttributes.ContentState else { fatalError("wrong state") }
        submitted.append(state)
        if state.health == "Waiting" { onCurrent?() }
    }
    func end(_ content: ActivityContent<A.ContentState>?, dismissalPolicy: ActivityUIDismissalPolicy) async {
        activityState = .ended
    }
}

@main enum PublishFixture {
    @MainActor static func main() async {
        // Fail instead of hanging if the new generation gets dropped along with the old.
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { print("FAIL: current waiting status never submitted"); exit(1) }
        let gateway = GatewayActivity()
        let original = GatewaySummary(clients: 1, transport: .usb, health: .serving, bytesPerSecond: 120, sessionBytes: 150)
        let current = GatewaySummary(clients: 0, transport: nil, health: .waiting, bytesPerSecond: 0, sessionBytes: 150)
        gateway.currentSummary = { original }
        gateway.start()
        await withCheckedContinuation { continuation in
            onCurrent = { onCurrent = nil; continuation.resume() }
            gateway.observeControl(peer: PeerID("a"), authenticated: true)
            gateway.update(original) // enqueues a MainActor SDK submission
            gateway.observeControl(peer: nil, authenticated: false)
            gateway.update(current) // still the same ActivityKit ID
        }
        guard submitted.count == 1, submitted.first?.health == "Waiting" else {
            print("FAIL: obsolete presentation submitted:", submitted.map(\.health)); exit(1)
        }
        gateway.end()
        print("Retired ready status never reaches the SDK double; current waiting status submitted once.")
    }
}
