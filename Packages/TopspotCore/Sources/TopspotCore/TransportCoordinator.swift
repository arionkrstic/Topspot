import Foundation

/// Joins the Auto demand policy (docs/DESIGN.md D03) to one client session.
///
/// The coordinator owns a `SessionMachine` and a `TransportPolicy`. Adapters post session
/// events through `handle(_:now:)` and demand measurements through `observe(_:)`; both
/// return the machine's effects, which the caller performs exactly as it would for a bare
/// machine. The coordinator performs no I/O and keeps no clock of its own.
///
/// Rules kept here, on top of the machine's own invariants:
/// - Only Auto moves data on demand, and only between peer Wi-Fi and BLE. Manual modes,
///   including USB only, are never moved by demand; a cable never becomes a recommendation.
/// - Nothing is recommended while BLE control is down or the peer is not yet authenticated.
///   Demand is still measured, so when control returns the policy reflects real load.
/// - A recommendation is forwarded only while one path is active and nothing is being
///   negotiated. Make-before-break and the final close stay with the machine.
/// - A peer Wi-Fi attempt in Auto that the gateway rejects, or whose data path fails before
///   it becomes ready, is a failed promotion and backs off in the policy. A working path that
///   fails is a link failure the machine handles at once; it is not a failed promotion.
/// - The policy hears each change of the active transport when the new path is ready, so
///   the high-speed dwell is measured from readiness, not from the proposal.
///
/// Samples are expected periodically; a promotion that is backing off is retried on the
/// first sample at or after `policy.promotionRetryNotBefore`.
public struct TransportCoordinator<Random: RandomSource> {
    public private(set) var machine: SessionMachine<Random>
    public private(set) var policy: TransportPolicy
    /// What the policy said about the most recent sample, whether or not it was forwarded.
    public private(set) var lastRecommendation: PolicyRecommendation = .stay
    /// Number of times a ready path became the active transport.
    public private(set) var activationCount = 0
    /// Peer Wi-Fi attempts in Auto that were rejected or failed before becoming ready.
    public private(set) var failedPromotionCount = 0
    private var random: Random
    private var reportedActive: TransportKind?

    public init(machine: SessionMachine<Random>, policy: TransportPolicy = TransportPolicy(), random: Random) {
        self.machine = machine
        self.policy = policy
        self.random = random
    }

    public var status: SessionStatus { machine.status }

    /// True when demand may move data: Auto, BLE control up and the peer authenticated.
    public var mayRecommend: Bool {
        machine.mode == .auto && machine.isStarted && machine.controlUp && machine.authorized
    }

    /// Passes a session event to the machine and keeps the policy in step with the result.
    public mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        apply(event, now: now)
    }

    /// Feeds one demand sample to the policy, using the machine's current active transport,
    /// and forwards a promotion or demotion only when the rules above allow it.
    /// - Parameter bluetoothDataHealthy: the data plane's view of BLE forwarding health. BLE is
    ///   also treated as unhealthy when either end does not offer BLE data.
    public mutating func observe(_ sample: DemandSample, bluetoothDataHealthy: Bool = true) -> [SessionEffect] {
        noteActivation(now: sample.time)
        let local = machine.localTransports
        let peer = machine.peerTransports ?? []
        let peerWiFiAvailable = local.contains(.peerWiFi) && peer.contains(.peerWiFi)
        let bluetoothUsable = bluetoothDataHealthy && local.contains(.bluetooth) && peer.contains(.bluetooth)
        let recommendation = policy.observe(sample, peerWiFiAvailable: peerWiFiAvailable,
                                            bluetoothDataHealthy: bluetoothUsable)
        lastRecommendation = recommendation
        guard mayRecommend, let current = machine.active,
              machine.pendingProposal == nil, machine.candidate == nil else { return [] }
        switch recommendation {
        case .stay:
            return []
        case .promote:
            guard current == .bluetooth else { return [] }
            return apply(.policyRecommends(.peerWiFi), now: sample.time)
        case .demote:
            guard current == .peerWiFi else { return [] }
            return apply(.policyRecommends(.bluetooth), now: sample.time)
        }
    }

    // MARK: - Private

    /// A peer Wi-Fi path is being proposed or brought up in Auto.
    private var peerWiFiAttemptInProgress: Bool {
        machine.mode == .auto
            && (machine.pendingProposal?.transport == .peerWiFi || machine.candidate == .peerWiFi)
    }

    private mutating func apply(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        let wasAttempting = peerWiFiAttemptInProgress
        let effects = machine.handle(event, now: now)
        if wasAttempting, !peerWiFiAttemptInProgress, machine.active != .peerWiFi,
           Self.endsAttemptAsFailure(event) {
            failedPromotionCount += 1
            policy.promotionFailed(at: now, random: &random)
        }
        noteActivation(now: now)
        return effects
    }

    /// Control loss, a mode change or a disconnect also end an attempt, but say nothing
    /// about whether peer Wi-Fi works, so they do not back off.
    private static func endsAttemptAsFailure(_ event: SessionEvent) -> Bool {
        switch event {
        case .received(.modeDecision(let decision)):
            return !decision.accepted
        case .dataFailed(.peerWiFi):
            return true
        default:
            return false
        }
    }

    private mutating func noteActivation(now: TimeInterval) {
        let current = machine.active
        guard current != reportedActive else { return }
        reportedActive = current
        guard let transport = current else { return }
        activationCount += 1
        policy.activated(transport, at: now)
    }
}

public extension TransportCoordinator where Random == SystemRandomSource {
    init(machine: SessionMachine<SystemRandomSource>, policy: TransportPolicy = TransportPolicy()) {
        self.init(machine: machine, policy: policy, random: SystemRandomSource())
    }
}
