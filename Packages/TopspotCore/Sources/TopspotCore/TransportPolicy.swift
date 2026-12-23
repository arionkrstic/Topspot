import Foundation

/// Initial, configurable hypotheses from docs/DESIGN.md D03. Not tuned constants.
public struct PolicyConfiguration: Equatable, Sendable {
    /// Promote BLE → peer Wi-Fi when offered demand exceeds this (bytes per second)...
    public var promoteRate: Double = 30_000
    /// ...continuously for at least this long.
    public var promoteSustain: TimeInterval = 3
    /// Or immediately when queued bytes exceed this.
    public var promoteQueuedBytes: Int = 64 * 1024
    /// Or when interactive latency exceeds this.
    public var interactiveLatencyLimit: TimeInterval = 0.5
    /// Demote peer Wi-Fi → BLE when offered demand stays below this...
    public var demoteRate: Double = 10_000
    /// ...for at least this long, with queues drained.
    public var demoteSustain: TimeInterval = 60
    /// Minimum time on the high-speed transport before a demand-based demotion.
    public var minimumHighSpeedDwell: TimeInterval = 30
    /// Failed promotions back off between these bounds.
    public var promotionBackoffMinimum: TimeInterval = 1
    public var promotionBackoffMaximum: TimeInterval = 60
    public var promotionBackoffAttempts: Int = 8

    public init() {}
}

/// One demand observation from the data plane. `offeredBytesPerSecond` counts bytes
/// applications handed to Topspot, not bytes delivered: a saturated BLE link shows low
/// delivered throughput, and that must not hide the need to promote.
public struct DemandSample: Equatable, Sendable {
    public var time: TimeInterval
    public var offeredBytesPerSecond: Double
    public var queuedBytes: Int
    public var interactiveLatency: TimeInterval?

    public init(time: TimeInterval, offeredBytesPerSecond: Double, queuedBytes: Int, interactiveLatency: TimeInterval? = nil) {
        self.time = time
        self.offeredBytesPerSecond = offeredBytesPerSecond
        self.queuedBytes = queuedBytes
        self.interactiveLatency = interactiveLatency
    }
}

public enum PolicyRecommendation: Equatable, Sendable {
    case stay
    /// Move data to peer Wi-Fi while BLE keeps carrying it until the new path is ready.
    case promote(PromotionCause)
    /// Move light traffic to BLE and close Topspot's own Wi-Fi stream once BLE is ready.
    case demote
}

public enum PromotionCause: Equatable, Sendable {
    case sustainedDemand, queueBacklog, interactiveLatency
}

/// Demand-driven choice between BLE and peer Wi-Fi in Auto mode. Hard link failures
/// are handled by `SessionMachine` directly and override everything here.
public struct TransportPolicy: Sendable {
    public let configuration: PolicyConfiguration
    private var highSince: TimeInterval?
    private var lowSince: TimeInterval?
    private var activeSince: TimeInterval?
    private(set) var activeTransport: TransportKind?
    private var promotionBackoff: RetryBackoff
    /// No promotion before this time; `infinity` once the backoff budget is spent.
    public private(set) var promotionRetryNotBefore: TimeInterval = -.infinity

    public init(configuration: PolicyConfiguration = PolicyConfiguration()) {
        self.configuration = configuration
        self.promotionBackoff = RetryBackoff(minimum: configuration.promotionBackoffMinimum,
                                             maximum: configuration.promotionBackoffMaximum,
                                             maxAttempts: configuration.promotionBackoffAttempts)
    }

    /// A sampler restart or discontinuity breaks the evidence of *continuous* high or low load.
    /// The working link, its dwell time and any failed-attempt budget are unaffected.
    mutating func resetDemandWindows() {
        highSince = nil
        lowSince = nil
    }

    /// Call when a transport becomes the active data path.
    public mutating func activated(_ transport: TransportKind, at time: TimeInterval) {
        setActiveTransport(transport, at: time)
    }

    /// Nil means no data path is bound. Do not carry demand or dwell through a link outage,
    /// even if the next working path uses the same transport.
    mutating func setActiveTransport(_ transport: TransportKind?, at time: TimeInterval) {
        if transport != activeTransport {
            resetDemandWindows()
        }
        activeTransport = transport
        activeSince = transport == nil ? nil : time
        if transport == .peerWiFi {
            promotionBackoff.reset()
            promotionRetryNotBefore = -.infinity
        }
    }

    /// Call when an attempted promotion failed. Returns when the next attempt may start,
    /// or nil when the attempt budget is spent until the next successful activation.
    @discardableResult
    public mutating func promotionFailed<R: RandomSource>(at time: TimeInterval, random: inout R) -> TimeInterval? {
        highSince = nil
        let retry = promotionBackoff.nextDelay(using: &random).map { time + $0 }
        promotionRetryNotBefore = retry ?? .infinity
        return retry
    }

    /// When a demand-based demotion falls due if demand stays low (P2.2): peer Wi-Fi is active
    /// and the latest sample was low, so both the low-demand sustain and the minimum dwell are
    /// running. Nil when no demotion is being timed. Lets the sampler slow down when idle and
    /// still sample on time.
    public var demotionDueAt: TimeInterval? {
        guard activeTransport == .peerWiFi, let since = lowSince, let active = activeSince else { return nil }
        return max(since + configuration.demoteSustain, active + configuration.minimumHighSpeedDwell)
    }

    /// Evaluates one sample. `peerWiFiAvailable` and `bluetoothDataHealthy` come from
    /// the session's link state; the policy never proposes an unavailable transport.
    public mutating func observe(_ sample: DemandSample,
                                 peerWiFiAvailable: Bool,
                                 bluetoothDataHealthy: Bool) -> PolicyRecommendation {
        guard let activeTransport else { return .stay }
        let config = configuration
        let now = sample.time

        // Each run of high or low demand is timed from its first sample.
        let high = sample.offeredBytesPerSecond > config.promoteRate
        let low = sample.offeredBytesPerSecond < config.demoteRate && sample.queuedBytes == 0
        highSince = high ? (highSince ?? now) : nil
        lowSince = low ? (lowSince ?? now) : nil

        switch activeTransport {
        case .bluetooth:
            guard peerWiFiAvailable, now >= promotionRetryNotBefore else { return .stay }
            if sample.queuedBytes > config.promoteQueuedBytes { return .promote(.queueBacklog) }
            if let latency = sample.interactiveLatency, latency > config.interactiveLatencyLimit {
                return .promote(.interactiveLatency)
            }
            if let since = highSince, now - since >= config.promoteSustain { return .promote(.sustainedDemand) }
            return .stay
        case .peerWiFi:
            guard bluetoothDataHealthy, let since = lowSince, let active = activeSince else { return .stay }
            let due = now - since >= config.demoteSustain && now - active >= config.minimumHighSpeedDwell
            return due ? .demote : .stay
        case .usb:
            // USB is a manual selection; no demand-based moves away from it.
            return .stay
        }
    }
}
