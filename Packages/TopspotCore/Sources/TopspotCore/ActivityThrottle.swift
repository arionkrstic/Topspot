import Foundation

/// What the iPhone's Live Activity shows (I1.2). Coarse by design: no destinations,
/// no client names, throughput rounded to a bucket.
public struct GatewaySummary: Equatable, Sendable {
    public enum Health: String, Equatable, Sendable { case serving, waiting, reconnecting, offline }

    public var clients: Int
    public var transport: TransportKind?
    public var health: Health
    public var bytesPerSecond: Double
    public var sessionBytes: Int64

    public init(clients: Int, transport: TransportKind?, health: Health, bytesPerSecond: Double, sessionBytes: Int64) {
        self.clients = clients
        self.transport = transport
        self.health = health
        self.bytesPerSecond = bytesPerSecond
        self.sessionBytes = sessionBytes
    }

    /// Coarse throughput label, so small changes do not cause updates.
    public var throughputBucket: String { Self.bucket(bytesPerSecond) }

    public static func bucket(_ rate: Double) -> String {
        guard rate.isFinite && rate >= 0 && rate < 1e18 else { return "Unavailable" }
        switch rate {
        case ..<1_000: return "Idle"
        case ..<50_000: return "Light"
        case ..<1_000_000: return "Moderate"
        default: return "Heavy"
        }
    }
}

/// Decides when to push a Live Activity update. State changes that matter to the user
/// go out at once; throughput and byte totals at most every `minimumInterval`.
/// Respects ActivityKit's update budget instead of streaming numbers.
public struct ActivityThrottle: Sendable {
    public let minimumInterval: TimeInterval
    public let staleAfter: TimeInterval
    private var lastPushed: GatewaySummary?
    private var lastPushAt: TimeInterval = -.infinity

    public init(minimumInterval: TimeInterval = 30, staleAfter: TimeInterval = 120) {
        self.minimumInterval = minimumInterval
        self.staleAfter = staleAfter
    }

    /// Returns true when `summary` should be pushed now, and records it as pushed.
    public mutating func shouldPush(_ summary: GatewaySummary, now: TimeInterval) -> Bool {
        guard now.isFinite, now >= lastPushAt else { return false }
        // The first summary and any change of clients, transport or health go out at once.
        if let last = lastPushed, last.clients == summary.clients, last.transport == summary.transport,
           last.health == summary.health {
            guard now - lastPushAt >= minimumInterval, last.throughputBucket != summary.throughputBucket
                    || last.sessionBytes != summary.sessionBytes else { return false }
        }
        lastPushed = summary
        lastPushAt = now
        return true
    }

    /// When the shown data should be marked stale if no update arrives.
    public func staleDate(now: TimeInterval) -> TimeInterval { now + staleAfter }
}
