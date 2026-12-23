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
final class GatewayActivity {
    private var activity: Activity<GatewayActivityAttributes>?
    private var throttle = ActivityThrottle()
    private var gate = GatewayRefreshGate()
    private var control = GatewayControlEpoch<PeerID>()
    private var observed = GatewayRateObservation<TransportKind>()
    private var publishedRate = false
    /// Main-queue reader; no transport, routing, trust, or power side effects.
    var currentSummary: (() -> GatewaySummary?)?
    /// When content was last pushed (uptime).
    private var lastPushAt: TimeInterval = -.infinity
    private struct Publication {
        let content: ActivityContent<GatewayActivityAttributes.ContentState>
        let ticket: GatewayRefreshGate.Ticket?
    }
    private var publisher: GatewayLatestDelivery<Publication>?

    func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, activity == nil else { return }
        throttle = ActivityThrottle()
        lastPushAt = ProcessInfo.processInfo.systemUptime
        let initial = currentSummary?() ?? GatewaySummary(clients: 0, transport: nil, health: .waiting,
                                                         bytesPerSecond: 0, sessionBytes: 0)
        // P2.5: the throttle counts the requested content as pushed, so the first update with
        // the same state (the effects pass right after Start) is not sent to ActivityKit again.
        _ = throttle.shouldPush(initial, now: lastPushAt)
        let id = UUID()
        control = GatewayControlEpoch()
        gate.start(id)
        observed = GatewayRateObservation()
        publishedRate = false
        _ = prepareSample(initial, at: lastPushAt)
        let initialCard = publication(initial, at: lastPushAt, rates: nil)
        activity = try? Activity.request(attributes: GatewayActivityAttributes(startedAt: Date(), session: id),
                                         content: initialCard.content)
        guard let created = activity else { gate.end(); return }
        gate.beginSubmission(initialCard.ticket)
        gate.finishSubmission(for: id)
        publisher = GatewayLatestDelivery { [weak self] card, finish in
            Task { @MainActor in
                // One activity can survive several control generations. A handoff can
                // retire this observation while its SDK submission waits on the main actor.
                guard let self, self.activity?.id == created.id,
                      let generation = card.content.state.controlGeneration, generation == self.gate.session,
                      created.activityState != .ended, created.activityState != .dismissed else {
                    finish(false); return
                }
                self.gate.beginSubmission(card.ticket)
                await created.update(card.content)
                self.gate.finishSubmission(for: generation)
                finish(true)
            }
        }
        register(id)
    }

    /// Called on the same main queue as the controller's published state. Peer identity
    /// is solely a local boundary detector and never appears in WidgetKit or a URL.
    func observeControl(peer: PeerID?, authenticated: Bool) {
        guard activity != nil, control.changed(peer: peer, authenticated: authenticated) else { return }
        let id = UUID()
        gate.start(id)
        register(id)
        // A replacement peer can have identical coarse labels. Do not throttle its fresh generation.
        throttle = ActivityThrottle()
    }

    /// No new timer: only the existing traffic-meter callback calls this method.
    func observeTraffic(down: Double, up: Double, now: TimeInterval) {
        guard activity != nil, let summary = currentSummary?() else { return }
        _ = prepareSample(summary, at: now)
        observed.record(down: down, up: up, now: now)
    }

    /// A returning timer or counter reset is a baseline, not a zero measurement.
    /// Invalidate an older numeric card even when its transport hasn't changed.
    func recordTrafficBaseline(now: TimeInterval) {
        guard activity != nil, let summary = currentSummary?() else { return }
        _ = prepareSample(summary, at: now)
        observed.recordBaseline(now: now)
    }

    private func prepareSample(_ summary: GatewaySummary, at now: TimeInterval)
        -> GatewayRateObservation<TransportKind>.Value? {
        let path = summary.health == .serving && summary.clients > 0 ? summary.transport : nil
        observed.setScope(gate.session, path)
        return observed.current(now: now)
    }

    private func register(_ id: UUID) {
        GatewayRefreshRegistry.shared.install(id) { [weak self] id, ticket, receipt in
            self?.refresh(session: id, ticket: ticket, receipt: receipt) ?? false
        }
    }

    func update(_ summary: GatewaySummary) {
        guard let activity else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // The throttle decides every change. When nothing changed for half the stale span,
        // the same content goes out again with a new stale date, at most once a minute, so
        // an idle but running gateway does not read as stale; stale then means updates
        // really stopped (the process is suspended or gone).
        let changed = throttle.shouldPush(summary, now: now)
        let hasSample = prepareSample(summary, at: now) != nil
        guard changed || hasSample != publishedRate || now - lastPushAt >= throttle.staleAfter / 2 else { return }
        push(summary, into: activity, now: now)
    }

    private func refresh(session: UUID, ticket: UUID, receipt: @escaping (Bool) -> Void) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let activity, activity.activityState == .active,
              gate.take(session: session, ticket: ticket, now: now),
              let summary = currentSummary?() else { return false }
        _ = throttle.shouldPush(summary, now: now)
        push(summary, into: activity, now: now) { [weak self] delivered in
            receipt(delivered && self?.gate.session == session && activity.activityState == .active)
        }
        return true
    }

    private func push(_ summary: GatewaySummary, into activity: Activity<GatewayActivityAttributes>,
                      now: TimeInterval, receipt: GatewayLatestDelivery<Publication>.Receipt? = nil) {
        guard let publisher, activity.activityState != .dismissed, activity.activityState != .ended else {
            receipt?(false); return
        }
        lastPushAt = now
        let sample = prepareSample(summary, at: now)
        publishedRate = sample != nil
        publisher.offer(publication(summary, at: now, rates: sample), receipt: receipt)
    }

    func end() {
        GatewayRefreshRegistry.shared.remove(gate.session)
        gate.end()
        guard let activity else { return }
        self.activity = nil
        publisher?.retire(); publisher = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    /// Ends this app's every gateway activity, including ones from an earlier process.
    func endAll() {
        GatewayRefreshRegistry.shared.remove(gate.session)
        gate.end()
        activity = nil
        publisher?.retire(); publisher = nil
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

    private func publication(_ summary: GatewaySummary, at now: TimeInterval,
                             rates: GatewayRateObservation<TransportKind>.Value?) -> Publication {
        let transport = summary.transport.map(Self.title) ?? "None"
        let health: String
        switch summary.health {
        case .serving: health = "Serving"
        case .waiting: health = "Waiting"
        case .reconnecting: health = "Reconnecting"
        case .offline: health = "Offline"
        }
        let lifetime = min(throttle.staleAfter, rates?.displayRemaining ?? throttle.staleAfter)
        let ticket = currentSummary == nil ? nil : gate.prepare(now: now, span: lifetime)
        let state = GatewayActivityAttributes.ContentState(
            clients: summary.clients, transport: transport, health: health,
            throughput: rates.map { GatewaySummary.bucket(Double($0.sum)) } ?? "Unavailable",
            sessionBytes: summary.sessionBytes, rateBytesPerSecond: rates?.sum, refreshTicket: ticket?.id,
            controlGeneration: gate.session, downBytesPerSecond: rates?.down, upBytesPerSecond: rates?.up)
        return Publication(content: .init(state: state, staleDate: Date().addingTimeInterval(lifetime)), ticket: ticket)
    }
}
