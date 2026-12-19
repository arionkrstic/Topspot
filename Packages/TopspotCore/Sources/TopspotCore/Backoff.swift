import Foundation

/// A source of uniform values in `0..<1`. Injected so tests are deterministic.
public protocol RandomSource {
    mutating func nextUnit() -> Double
}

public struct SystemRandomSource: RandomSource {
    public init() {}
    public mutating func nextUnit() -> Double { Double.random(in: 0..<1) }
}

/// Exponential backoff with jitter, bounded on both ends and in attempt count.
/// Delay for attempt `n` (0-based) is drawn from `[d/2, d]` where
/// `d = min(maximum, minimum * 2^n)`, then clamped to `[minimum, maximum]`.
public struct RetryBackoff: Equatable, Sendable {
    public let minimum: TimeInterval
    public let maximum: TimeInterval
    public let maxAttempts: Int
    public private(set) var attempts: Int = 0

    public init(minimum: TimeInterval = 1, maximum: TimeInterval = 60, maxAttempts: Int = 8) {
        precondition(minimum > 0 && maximum >= minimum && maxAttempts > 0)
        self.minimum = minimum
        self.maximum = maximum
        self.maxAttempts = maxAttempts
    }

    public var isExhausted: Bool { attempts >= maxAttempts }

    /// The next delay, or nil once the attempt budget is spent.
    public mutating func nextDelay<R: RandomSource>(using random: inout R) -> TimeInterval? {
        guard !isExhausted else { return nil }
        let exponent = Double(min(attempts, 30))
        let ceiling = min(maximum, minimum * pow(2, exponent))
        let unit = min(max(random.nextUnit(), 0), 1)
        let jittered = ceiling / 2 + unit * (ceiling / 2)
        attempts += 1
        return min(max(jittered, minimum), maximum)
    }

    public mutating func reset() { attempts = 0 }
}
