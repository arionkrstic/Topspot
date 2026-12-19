import ActivityKit
import Foundation
import TopspotCore

/// Starts, throttles and ends the gateway Live Activity. Stopping the gateway always
/// ends it, and a new process ends any activity an earlier run left behind (for example
/// after the system ended the app), since a fresh gateway is never serving. Updates
/// follow `ActivityThrottle`, and data is marked stale if updates stop. The activity is
/// status only; it never extends execution.
///
/// Wording: health is Serving only while a data link is bound and cellular is available;
/// a Bluetooth control link alone reads Waiting, with no transport, and nothing here ever
/// says Internet or Online (`StatusPresentation`).
/// Status: not yet compiled on an Apple SDK.
final class GatewayActivity {
    private var activity: Activity<GatewayActivityAttributes>?
    private var throttle = ActivityThrottle()
    /// When content was last pushed (uptime).
    private var lastPushAt: TimeInterval = -.infinity
    /// The last update handed to ActivityKit. Updates and the end run in this order, so a
    /// late update can never land after the end.
    private var pending: Task<Void, Never>?

    func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
        throttle = ActivityThrottle()
        lastPushAt = ProcessInfo.processInfo.systemUptime
        let initial = GatewaySummary(clients: 0, transport: nil, health: .waiting, bytesPerSecond: 0, sessionBytes: 0)
        // P2.5: the throttle counts the requested content as pushed, so the first update with
        // the same state (the effects pass right after Start) is not sent to ActivityKit again.
        _ = throttle.shouldPush(initial, now: lastPushAt)
        let state = Self.content(initial)
        activity = try? Activity.request(attributes: GatewayActivityAttributes(startedAt: Date()),
                                         content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(throttle.staleAfter)))
    }

    func update(_ summary: GatewaySummary) {
        guard let activity else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // The throttle decides every change. When nothing changed for half the stale span,
        // the same content goes out again with a new stale date, at most once a minute, so
        // an idle but running gateway does not read as stale; stale then means updates
        // really stopped (the process is suspended or gone).
        let changed = throttle.shouldPush(summary, now: now)
        guard changed || now - lastPushAt >= throttle.staleAfter / 2 else { return }
        lastPushAt = now
        let content = ActivityContent(state: Self.content(summary), staleDate: Date().addingTimeInterval(throttle.staleAfter))
        let previous = pending
        pending = Task {
            await previous?.value
            await activity.update(content)
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        let previous = pending
        pending = nil
        Task {
            await previous?.value
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Ends this app's every gateway activity, including ones from an earlier process.
    func endAll() {
        activity = nil
        pending = nil
        let existing = Activity<GatewayActivityAttributes>.activities
        guard !existing.isEmpty else { return }
        Task {
            for stale in existing { await stale.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// A transport's name for a title or the Live Activity: "Peer-to-peer Wi-Fi", "Bluetooth", "USB".
    static func title(_ kind: TransportKind) -> String {
        let name = StatusPresentation.name(kind)
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    private static func content(_ summary: GatewaySummary) -> GatewayActivityAttributes.ContentState {
        let transport = summary.transport.map(title) ?? "None"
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
