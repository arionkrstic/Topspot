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
        // A NaN draw passed through `min`/`max` unchanged and made the delay NaN, a wake that never
        // comes due, so recovery stalled. It counts as 0, the shortest delay in range
        // (CoverageGapTests.testBackoffClampsEveryDrawIntoItsRange).
        let drawn = random.nextUnit()
        let unit = drawn.isNaN ? 0 : min(max(drawn, 0), 1)
        let jittered = ceiling / 2 + unit * (ceiling / 2)
        attempts += 1
        return min(max(jittered, minimum), maximum)
    }

    public mutating func reset() { attempts = 0 }
}

/// Deadline arithmetic shared by the session and gateway machines (P2.2).
public enum Deadline {
    /// `value` clamped to `range`. A value that is not finite counts as the upper bound, so no
    /// configuration can wait forever.
    public static func clamped(_ value: TimeInterval, to range: ClosedRange<TimeInterval>) -> TimeInterval {
        guard value.isFinite else { return range.upperBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// The earliest of `times`, ignoring nils; nil when every one is nil.
    public static func earliest(_ times: TimeInterval?...) -> TimeInterval? {
        times.lazy.compactMap { $0 }.min()
    }
}

/// Coalesces a machine's deadlines into one wake (P2.2).
///
/// A machine computes, from its state, the earliest deadline a `tick` would act on, and passes
/// it here after every event. A wake is requested only when that time differs from the one
/// already requested, so each event adds at most one wake, a deadline that coincides with the
/// pending wake adds none, and after a tick the next deadline is requested once. When nothing is
/// pending the plan forgets its wake: a wake that still fires finds nothing to do, because
/// `tick` is idempotent when nothing is due.
///
/// This is correct whether the adapter's scheduler keeps every wake or lets a later request
/// supersede an earlier one (`WakeScheduler`): the most recent request is always the earliest
/// pending deadline, and the tick it causes requests the next one. Superseding removes the
/// stale wakes of deadlines that were met early (an authentication, an answered proposal, a
/// ready path), so it is the recommended scheduler (docs/POWER.md).
public struct WakePlan: Equatable, Sendable {
    /// The wake last requested for the earliest pending deadline; nil when none is pending.
    public private(set) var requested: TimeInterval?

    public init() {}

    /// Takes the machine's earliest pending deadline after an event. Returns the time of the one
    /// wake to request, or nil when the wake already requested covers it or nothing is pending.
    public mutating func update(earliest: TimeInterval?) -> TimeInterval? {
        // A nil `earliest` (nothing pending) clears `requested` and returns nil.
        guard earliest != requested else { return nil }
        requested = earliest
        return earliest
    }
}
