// ActivityKit is deliberately replaced by a controllable recorder. The production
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
private var afterSubmission: (() -> Void)?
private var lastDisplayed: GatewayActivityAttributes.ContentState?
private var suspendNextUpdate: (() -> Void)?
private var continueUpdate: CheckedContinuation<Void, Never>?
final class Activity<A: ActivityAttributes> {
    let id = UUID().uuidString
    var activityState = ActivityState.active
    static var activities: [Activity<A>] { [] }
    static func request(attributes: A, content: ActivityContent<A.ContentState>) throws -> Activity<A> {
        lastDisplayed = content.state as? GatewayActivityAttributes.ContentState
        return Activity()
    }
    @MainActor func update(_ content: ActivityContent<A.ContentState>) async {
        guard let state = content.state as? GatewayActivityAttributes.ContentState else { fatalError("wrong state") }
        if let ready = suspendNextUpdate {
            suspendNextUpdate = nil
            await withCheckedContinuation { continueUpdate = $0; ready() }
        }
        lastDisplayed = state
        submitted.append(state)
        let notified = afterSubmission; afterSubmission = nil; notified?()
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

        // Delay an actual ActivityKit update and queue another same-generation update.
        // Neither is on the card yet. A tap on the displayed initial card should still
        // read the current summary and receive a receipt only after that read is submitted.
        let second = GatewayActivity()
        second.currentSummary = { current }; second.start()
        guard let shown = lastDisplayed, let generation = shown.controlGeneration,
              let ticket = shown.refreshTicket else { fatalError("No refresh on initial card") }
        await withCheckedContinuation { ready in
            suspendNextUpdate = { ready.resume() }
            second.update(original)
        }
        second.update(current)
        var reads = 0
        second.currentSummary = {
            reads += 1
            continueUpdate?.resume(); continueUpdate = nil
            return current
        }
        let refreshed = await GatewayRefreshRegistry.shared.refresh(generation, ticket)
        guard refreshed, reads == 1, lastDisplayed?.health == "Waiting" else {
            print("FAIL: displaying a valid refresh while replacements are backlogged:", refreshed, reads); exit(1)
        }
        let replayed = await GatewayRefreshRegistry.shared.refresh(generation, ticket)
        guard !replayed, reads == 1 else { fatalError("Queued update rearmed a consumed ticket") }
        second.end()
        print("Displayed refresh remains usable through a stalled SDK update and queued replacement; no replay.")

        // Feed two genuine intervals separated by an unavailable interval. A
        // same-generation counter discontinuity must remove the displayed rate
        // even when the previous number and its refresh ticket are not yet stale.
        let meter = GatewayActivity()
        meter.currentSummary = { original }; meter.start()
        let t = ProcessInfo.processInfo.systemUptime
        func expect(_ expected: Int64?, after observation: () -> Void) async {
            await withCheckedContinuation { next in
                afterSubmission = { next.resume() }
                observation()
                meter.update(original)
            }
            precondition(lastDisplayed?.rateBytesPerSecond == expected, "SDK rate differs from phone observation")
        }
        meter.recordTrafficBaseline(now: t - 3)
        await expect(32) { meter.observeTraffic(down: 24, up: 8, now: t - 2) }
        await expect(nil) { meter.recordTrafficBaseline(now: t - 1) }
        await expect(0) { meter.observeTraffic(down: 0, up: 0, now: t) }
        meter.end()
        print("Live Activity cleared a numeric rate at counter discontinuity; the next measured idle interval published zero.")
    }
}
