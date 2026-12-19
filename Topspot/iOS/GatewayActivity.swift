import ActivityKit
import Foundation
import TopspotCore

/// Starts, throttles and ends the gateway Live Activity. Stopping the gateway always
/// ends it. Updates follow `ActivityThrottle`, and data is marked stale if updates stop.
/// Status: not yet compiled on an Apple SDK.
final class GatewayActivity {
    private var activity: Activity<GatewayActivityAttributes>?
    private var throttle = ActivityThrottle()

    func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
        let state = Self.content(GatewaySummary(clients: 0, transport: nil, health: .waiting, bytesPerSecond: 0, sessionBytes: 0))
        activity = try? Activity.request(attributes: GatewayActivityAttributes(startedAt: Date()),
                                         content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(throttle.staleAfter)))
    }

    func update(_ summary: GatewaySummary) {
        guard let activity else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard throttle.shouldPush(summary, now: now) else { return }
        let content = ActivityContent(state: Self.content(summary), staleDate: Date().addingTimeInterval(throttle.staleAfter))
        Task { await activity.update(content) }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    private static func content(_ summary: GatewaySummary) -> GatewayActivityAttributes.ContentState {
        let transport = summary.transport.map(StatusPresentation.name) ?? "None"
        let health: String
        switch summary.health {
        case .serving: health = "Serving"
        case .waiting: health = "Waiting"
        case .reconnecting: health = "Reconnecting"
        case .offline: health = "Offline"
        }
        return .init(clients: summary.clients, transport: transport, health: health,
                     throughput: summary.throughputBucket, sessionBytes: summary.sessionBytes)
    }
}
