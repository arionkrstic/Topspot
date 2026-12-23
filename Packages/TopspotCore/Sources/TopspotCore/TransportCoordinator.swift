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
/// - A peer Wi-Fi attempt in Auto that the gateway rejects or never answers (D1.6), or whose
///   data path fails or misses its setup deadline (D1.5) before it becomes ready, is a failed
///   promotion and backs off in the policy. A working path that fails is a link failure the
///   machine handles at once; it is not a failed promotion.
/// - A demotion to BLE in Auto that is rejected, unanswered (D1.6), or accepted but fails
///   or times out before readiness (D1.5) backs off here,
///   with the policy's promotion backoff bounds, until the active transport next changes. The
///   policy itself has no demotion backoff, so without this a lost decision would be followed by
///   a new demotion at the next sample, every proposal deadline, for as long as demand stays low.
/// - The policy hears each change of the active transport when the new path is ready, so
///   the high-speed dwell is measured from readiness, not from the proposal.
///
/// Samples are expected periodically; a promotion that is backing off is retried on the
/// first sample at or after `policy.promotionRetryNotBefore`.
///
/// Demand measurement (D16) lives here too, so the gateway's view reaches the policy without
/// adapter glue. `record(_:)` takes the Mac's counter readings into the coordinator's
/// `DemandMeter` and observes each sample it emits. Gateway demand reports and pongs received
/// over BLE control go into the same meter, but only while the machine accepts messages from
/// the authenticated peer; everything learned from a control link is forgotten when it ends.
/// In Auto, while BLE carries data and data flows, `record(_:)` also sends a BLE control ping
/// every few seconds to a gateway that supports it, and the round-trip time becomes the
/// meter's interactive latency. `observe(_:)` remains for callers that measure elsewhere.
public struct TransportCoordinator<Random: RandomSource> {
    public private(set) var machine: SessionMachine<Random>
    public private(set) var policy: TransportPolicy
    /// The Mac's demand meter, fed by `record(_:)` and by gateway reports and pongs.
    public private(set) var meter = DemandMeter()
    public private(set) var probe = ControlLatencyProbe()
    /// Latest BLE control round-trip observation on the current authenticated control link.
    public private(set) var lastControlRoundTrip: TimeInterval?
    /// What the policy said about the most recent sample, whether or not it was forwarded.
    public private(set) var lastRecommendation: PolicyRecommendation = .stay
    /// Number of times a ready path became the active transport.
    public private(set) var activationCount = 0
    /// Peer Wi-Fi attempts in Auto that were rejected or failed before becoming ready.
    public private(set) var failedPromotionCount = 0
    /// Demotions to BLE in Auto that were rejected, unanswered or failed before readiness.
    public private(set) var failedDemotionCount = 0
    /// No demotion is forwarded before this time; `-infinity` when none failed since the active
    /// transport last changed, `infinity` once the backoff budget is spent.
    public private(set) var demotionRetryNotBefore: TimeInterval = -.infinity
    // Control can survive several data activations. A probe measures BLE data
    // latency only if its entire round trip belongs to the same activation.
    private var probeDataActivation: Int?
    private var demotionBackoff: RetryBackoff
    private var random: Random

    public init(machine: SessionMachine<Random>, policy: TransportPolicy = TransportPolicy(), random: Random) {
        self.machine = machine
        self.policy = policy
        self.random = random
        let bounds = policy.configuration
        self.demotionBackoff = RetryBackoff(minimum: bounds.promotionBackoffMinimum,
                                            maximum: bounds.promotionBackoffMaximum,
                                            maxAttempts: bounds.promotionBackoffAttempts)
    }

    public var status: SessionStatus { machine.status }

    /// True when demand may move data: Auto, BLE control up and the peer authenticated.
    public var mayRecommend: Bool {
        machine.mode == .auto && machine.isStarted && machine.controlUp && machine.authorized
    }

    /// R4: a started session that gave up and waits for the user: offline, BLE control neither
    /// up nor being connected, no data path open or coming up, and no deadline left for a tick
    /// (`nextDeadline` nil), so nothing changes until an outside event such as Connect. This is
    /// `offline(.controlLost)` once the recovery budget is spent (D19, D29) and
    /// `offline(.gatewayStopped)`. Control recovery with live data in its grace window, and an
    /// offline status with control up (no cellular, a refused mode), are not waiting.
    public var isWaitingForUser: Bool {
        guard machine.isStarted, case .offline = machine.status else { return false }
        return !machine.controlUp && !machine.controlConnecting && machine.active == nil
            && machine.candidate == nil && machine.nextDeadline == nil
    }

    /// Passes a session event to the machine and keeps the policy in step with the result.
    /// A gateway demand report or a pong is taken into the meter first, if the machine accepts
    /// messages from the peer at that moment; the machine itself ignores both.
    public mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        if case .received(let message) = event, machine.peerMessagesAccepted {
            switch message {
            case .gatewayDemand(let report): meter.noteGatewayReport(report, receivedAt: now)
            case .pong(let pong): if let roundTrip = probe.pongReceived(pong, now: now) { noteRoundTrip(roundTrip) }
            default: break
            }
        }
        let oldSession = machine.userSessionGeneration
        let effects = apply(event, now: now)
        if machine.userSessionGeneration != oldSession {
            // Prior-peer failures or demand history say nothing about a new user session.
            // Keep lifetime counters. Ordinary control reconnection never refreshes this budget.
            policy = TransportPolicy(configuration: policy.configuration)
            lastRecommendation = .stay
        }
        if !machine.peerMessagesAccepted {
            meter.forgetControlMeasurements()
            probe.reset()
            lastControlRoundTrip = nil
        }
        return effects
    }

    /// Takes one reading of the Mac's data-plane counters. When the meter emits a sample, the
    /// policy observes it exactly as `observe(_:)` would, and a BLE control ping may follow.
    /// Reading times must come from the same clock as the `now` passed to `handle(_:now:)`,
    /// because a round trip is measured from a ping sent here to a pong handled there.
    public mutating func record(_ reading: DemandReading, bluetoothDataHealthy: Bool = true) -> DemandStep {
        if let waited = probe.expire(now: reading.time) { noteRoundTrip(waited) }
        let priorGaps = meter.gaps
        guard let measurement = meter.record(reading) else {
            // Early readings still contribute to the same window. Only a discontinuity
            // invalidates the policy's prior run of high/low measurements.
            if meter.gaps != priorGaps { policy.resetDemandWindows() }
            return DemandStep(measurement: nil, effects: [])
        }
        var effects = observe(measurement.sample, bluetoothDataHealthy: bluetoothDataHealthy)
        if let ping = probe.pingIfDue(now: reading.time, eligible: probeEligible(measurement.sample)) {
            probeDataActivation = activationCount
            effects.append(.send(.ping(ping)))
        }
        return DemandStep(measurement: measurement, effects: effects)
    }

    /// Forgets the meter's baseline and any gateway report, for example when sampling stops.
    public mutating func resetDemand() {
        meter.reset()
        policy.resetDemandWindows()
    }

    /// How long the adapter may wait before its next `record(_:)` (P2.2), asked right after a
    /// reading at `now`.
    ///
    /// R4: while the session has nothing to sample (`isWaitingForUser`), readings may be
    /// `DemandMeterConfiguration.unattendedInterval` (30 s, D28) apart; the meter starts a new
    /// baseline at each, and Connect restarts the app's sampler, so nothing is measured late.
    /// Otherwise the meter's interval (1 s) unless all of these hold, then the meter's
    /// idle interval (4 s):
    /// - the meter has seen `quietSamplesBeforeIdle` quiet samples in a row (`DemandMeter`);
    /// - no BLE control ping waits for its answer, so a lost one is still timed out promptly;
    /// - no proposal or candidate is in flight, so a new path is measured from its first second.
    /// In Auto, a demotion that falls due sooner is sampled when due, so an idle peer Wi-Fi link
    /// still moves to BLE on time. A burst after an idle reading is seen at most one idle interval
    /// later; from that sample on readings are 1 s apart again, so a sustained-demand promotion
    /// comes at most `idleInterval - interval` later than with 1 s readings (docs/POWER.md).
    public func recommendedSampleInterval(now: TimeInterval) -> TimeInterval {
        if isWaitingForUser { return DemandMeterConfiguration.unattendedInterval }
        let (base, idle) = (meter.configuration.interval, meter.recommendedInterval)
        guard idle > base, !probe.awaitingAnswer, machine.pendingProposal == nil, machine.candidate == nil else {
            return base
        }
        if mayRecommend, let policyDue = policy.demotionDueAt {
            let due = max(policyDue, demotionRetryNotBefore)
            if due > now { return min(idle, max(base, due - now)) }
        }
        return idle
    }

    /// Feeds one demand sample to the policy, using the machine's current active transport,
    /// and forwards a promotion or demotion only when the rules above allow it.
    /// - Parameter bluetoothDataHealthy: the data plane's view of BLE forwarding health. BLE is
    ///   also treated as unhealthy when either end does not offer BLE data.
    public mutating func observe(_ sample: DemandSample, bluetoothDataHealthy: Bool = true) -> [SessionEffect] {
        noteActivation(now: sample.time)
        let (local, peer) = (machine.localTransports, machine.peerTransports ?? [])
        let recommendation = policy.observe(
            sample, peerWiFiAvailable: local.contains(.peerWiFi) && peer.contains(.peerWiFi),
            bluetoothDataHealthy: bluetoothDataHealthy && local.contains(.bluetooth) && peer.contains(.bluetooth))
        lastRecommendation = recommendation
        guard mayRecommend, let current = machine.active,
              machine.pendingProposal == nil, machine.candidate == nil else { return [] }
        switch recommendation {
        case .promote where current == .bluetooth:
            return apply(.policyRecommends(.peerWiFi), now: sample.time)
        case .demote where current == .peerWiFi && sample.time >= demotionRetryNotBefore:
            return apply(.policyRecommends(.bluetooth), now: sample.time)
        case .stay, .promote, .demote:
            return []
        }
    }

    // MARK: - Private

    /// BLE control round trips stand for interactive latency only while BLE carries the data.
    private mutating func noteRoundTrip(_ roundTrip: TimeInterval) {
        lastControlRoundTrip = roundTrip
        if machine.active == .bluetooth, probeDataActivation == activationCount {
            meter.noteInteractiveLatency(roundTrip)
        }
    }

    /// Probe only where the answer can matter and costs little: Auto, BLE carrying data that
    /// is actually flowing, and a gateway that answers pings.
    private func probeEligible(_ sample: DemandSample) -> Bool {
        machine.mode == .auto && machine.peerMessagesAccepted && machine.active == .bluetooth
            && machine.peerFeatures?.contains(.controlPing) == true
            && (sample.offeredBytesPerSecond > 0 || sample.queuedBytes > 0)
    }

    /// A peer Wi-Fi path is being proposed or brought up in Auto.
    private var peerWiFiAttemptInProgress: Bool {
        machine.mode == .auto
            && (machine.pendingProposal?.transport == .peerWiFi || machine.candidate == .peerWiFi)
    }

    /// A demotion to BLE is being proposed or brought up in Auto while peer Wi-Fi carries data.
    private var demotionInProgress: Bool {
        machine.mode == .auto && machine.active == .peerWiFi
            && (machine.pendingProposal?.transport == .bluetooth || machine.candidate == .bluetooth)
    }

    private mutating func apply(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        let wasAttempting = peerWiFiAttemptInProgress
        let wasDemoting = demotionInProgress
        let timeoutsBefore = machine.dataSetupTimeouts
        let unansweredBefore = machine.proposalTimeouts
        let effects = machine.handle(event, now: now)
        // A candidate that missed its setup deadline, or a proposal that missed its answer
        // deadline (D1.6), ends on a tick, not on a failure event.
        let timedOut = machine.dataSetupTimeouts != timeoutsBefore ? machine.lastDataSetupTimeout : nil
        let unanswered = machine.proposalTimeouts != unansweredBefore ? machine.lastProposalTimeout : nil
        if wasAttempting, !peerWiFiAttemptInProgress, machine.active != .peerWiFi,
           Self.endsAttemptAsFailure(event, for: .peerWiFi) || timedOut == .peerWiFi || unanswered == .peerWiFi {
            failedPromotionCount += 1
            policy.promotionFailed(at: now, random: &random)
        }
        if wasDemoting, !demotionInProgress, machine.active == .peerWiFi, machine.candidate == nil,
           Self.endsAttemptAsFailure(event, for: .bluetooth) || timedOut == .bluetooth || unanswered == .bluetooth {
            // D1.6: the next demotion waits for the backoff; once its budget is spent, demotions
            // wait until the active transport changes.
            failedDemotionCount += 1
            demotionRetryNotBefore = demotionBackoff.nextDelay(using: &random).map { now + $0 } ?? .infinity
        }
        noteActivation(now: now)
        return effects
    }

    /// Control loss, a mode change or a disconnect also end an attempt, but say nothing
    /// about whether the proposed path works, so they do not back off.
    private static func endsAttemptAsFailure(_ event: SessionEvent, for transport: TransportKind) -> Bool {
        switch event {
        case .received(.modeDecision(let decision)): return !decision.accepted
        // A stale notice cannot end an attempt in the machine; the caller also
        // requires an attempt to have actually ended before it counts a failure.
        case .received(.gatewayStatus(let status)): return transport == .peerWiFi && status.lostPeerProposalID != nil
        case .dataFailed(let kind): return kind == transport
        default: return false
        }
    }

    private mutating func noteActivation(now: TimeInterval) {
        let current = machine.active
        guard current != policy.activeTransport else { return }
        meter.forgetInteractiveLatency()
        policy.setActiveTransport(current, at: now)
        // A new working path starts a new demotion budget.
        demotionBackoff.reset()
        demotionRetryNotBefore = -.infinity
        if current != nil { activationCount += 1 }
    }
}

/// What one reading produced: the measurement, if a sample was due, and the effects to perform.
public struct DemandStep: Equatable, Sendable {
    public var measurement: DemandMeasurement?
    public var effects: [SessionEffect]
}

public extension TransportCoordinator where Random == SystemRandomSource {
    init(machine: SessionMachine<SystemRandomSource>, policy: TransportPolicy = TransportPolicy()) {
        self.init(machine: machine, policy: policy, random: SystemRandomSource())
    }
}
