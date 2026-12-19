import ActivityKit
import Foundation
import TopspotCore

/// Starts, throttles and ends the gateway Live Activity. Stopping the gateway always
/// ends it, and a new process ends any activity an earlier run left behind (for example
/// after the system ended the app), since a fresh gateway is never serving. Updates
/// follow `ActivityThrottle`, and data is marked stale if updates stop. The activity is
/// status only; it never extends execution.
/// Status: not yet compiled on an Apple SDK.
final class GatewayActivity {
    private var activity: Activity<GatewayActivityAttributes>?
    private var throttle = ActivityThrottle()

    func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
        throttle = ActivityThrottle()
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

    /// Ends this app's every gateway activity, including ones from an earlier process.
    func endAll() {
        activity = nil
        let existing = Activity<GatewayActivityAttributes>.activities
        guard !existing.isEmpty else { return }
        Task {
            for stale in existing { await stale.end(nil, dismissalPolicy: .immediate) }
        }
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
