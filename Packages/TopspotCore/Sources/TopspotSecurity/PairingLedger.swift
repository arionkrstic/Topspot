import Foundation

/// The gateway's persistent record of failed pairing attempts and lockouts
/// (docs/SECURITY.md gap 4). `PairingWindow` owns one; the app saves it through
/// `DeviceStore.save(_:)` after every change and loads it with `DeviceStore.pairingLedger(now:)`
/// at launch, so restarting the app or opening a new window does not reset the count.
///
/// Times are wall-clock seconds (`Date().timeIntervalSince1970`): uptime restarts at boot.
/// The ledger never credits time it has not seen pass. If the clock reads earlier than the
/// latest time the ledger recorded, every stored time moves back by the difference, so a
/// lockout keeps the remaining duration it had then; it never ends early. A clock set
/// forward does end a lockout early; doing that needs the unlocked phone (gap 9).
///
/// Repeated lockouts escalate: the n-th lockout lasts `lockout × 2^(n-1)`, at most
/// `maximumLockout` (24 h by default). Each full `escalationDecay` (24 h) after a lockout
/// ends without another one steps the count down by one, and a completed pairing resets it.
public struct PairingLedger: Codable, Equatable, Sendable {
    public struct Policy: Equatable, Sendable {
        /// Failures within `failureSpan` that start a lockout.
        public var failureLimit = 5
        public var failureSpan: TimeInterval = 600
        /// The first lockout; each later one doubles, up to `maximumLockout`.
        public var lockout: TimeInterval = 600
        public var maximumLockout: TimeInterval = 86_400
        public var escalationDecay: TimeInterval = 86_400
        /// The lockout a missing, unreadable or corrupt ledger starts.
        public var failSafeLockout: TimeInterval = 120

        public init() {}
    }

    public static let currentFormat = 1
    /// Failure timestamps kept at most; older ones are dropped first.
    public static let maximumStoredFailures = 32
    static let maximumEncodedSize = 4096
    static let maximumLockoutCount = 64
    /// A stored time further than this from 1970 (about year 33,700, either way) makes a ledger
    /// corrupt. Far beyond it a `Double` no longer holds whole seconds (past about 9e15), and
    /// past about 1e19 a 10-minute lockout added to a time, or kept while the times move back to
    /// the clock, rounds away. A clock really set that far ahead costs one `failSafe` lockout.
    static let maximumStoredTime: TimeInterval = 1e12

    // Every field is decoded from a saved ledger; the defaults are only for `init()`.
    public private(set) var format = PairingLedger.currentFormat
    /// Failures inside the current span, oldest first.
    public private(set) var failures: [TimeInterval] = []
    /// End of the latest lockout. Kept after it passes, for escalation decay.
    public private(set) var lockedUntil: TimeInterval?
    /// Lockouts that count towards escalation.
    public private(set) var lockoutCount = 0
    /// The latest time the ledger was given.
    public private(set) var lastSeen: TimeInterval?

    /// An empty ledger, for a device that has never paired.
    public init() {}

    /// What a missing, unreadable or corrupt ledger becomes: pairing locked for
    /// `policy.failSafeLockout`, counted as one lockout for escalation.
    public static func failSafe(now: TimeInterval, policy: Policy = Policy()) -> PairingLedger {
        var ledger = PairingLedger()
        let start = now.isFinite ? now : 0
        ledger.lastSeen = start
        ledger.lockedUntil = start + max(0, policy.failSafeLockout)
        ledger.lockoutCount = 1
        return ledger
    }

    /// Seconds until pairing unlocks. Measured from the latest time the ledger recorded when
    /// the clock reads earlier than that.
    public func remainingLockout(now: TimeInterval) -> TimeInterval {
        guard let lockedUntil else { return 0 }
        let reference = now.isFinite ? max(now, lastSeen ?? now) : (lastSeen ?? lockedUntil)
        return max(0, lockedUntil - reference)
    }

    public func isLocked(now: TimeInterval) -> Bool { remainingLockout(now: now) > 0 }

    /// Records the current time. If the clock went back, moves every stored time back by the
    /// same amount and returns that (negative) shift; otherwise returns 0.
    @discardableResult
    public mutating func observe(now: TimeInterval) -> TimeInterval {
        guard now.isFinite else { return 0 }
        guard let seen = lastSeen, now < seen else {
            lastSeen = now
            return 0
        }
        let shift = now - seen
        failures = failures.map { $0 + shift }
        lockedUntil = lockedUntil.map { $0 + shift }
        lastSeen = now
        return shift
    }

    /// A code mismatch, bad commitment, bad confirmation or timeout.
    public mutating func recordFailure(now: TimeInterval, policy: Policy = Policy()) {
        observe(now: now)
        guard let reference = lastSeen else { return }
        failures = failures.filter { reference - $0 < policy.failureSpan } + [reference]
        if failures.count > Self.maximumStoredFailures {
            failures.removeFirst(failures.count - Self.maximumStoredFailures)
        }
        guard failures.count >= policy.failureLimit else { return }
        if let previousEnd = lockedUntil, reference > previousEnd, policy.escalationDecay > 0 {
            let quietSteps = min((reference - previousEnd) / policy.escalationDecay, Double(Self.maximumLockoutCount))
            lockoutCount = max(0, lockoutCount - Int(quietSteps))
        }
        lockoutCount = min(lockoutCount + 1, Self.maximumLockoutCount)
        let escalated = policy.lockout * Double(sign: .plus, exponent: lockoutCount - 1, significand: 1)
        let duration = max(0, min(escalated, policy.maximumLockout))
        lockedUntil = max(lockedUntil ?? reference, reference + duration)
        failures = []
    }

    /// A pairing completed, which only happens with the user confirming on both screens.
    public mutating func recordSuccess() {
        failures = []
        lockoutCount = 0
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Only non-finite numbers fail to encode; an empty result loads as corrupt, which fails safe.
        return (try? encoder.encode(self)) ?? Data()
    }

    /// Decodes a saved ledger and brings it to `now`. Anything oversized, malformed, of another
    /// format, missing a required key (`format`, `failures`, `lockoutCount`: the synthesized
    /// decoder ignores the property defaults) or with impossible values, including a time beyond
    /// `maximumStoredTime`, yields `failSafe`. A lockout longer than the policy's maximum is
    /// shortened to it, counted from the later of `lastSeen` and `now`, and only the newest
    /// `maximumStoredFailures` failures are kept. A missing `lockedUntil` or `lastSeen` is how an
    /// unlocked or never-used ledger is saved, so it is read as such.
    public static func decode(_ data: Data, now: TimeInterval, policy: Policy = Policy()) -> PairingLedger {
        guard data.count <= maximumEncodedSize,
              var ledger = try? JSONDecoder().decode(PairingLedger.self, from: data),
              ledger.isWellFormed else {
            return failSafe(now: now, policy: policy)
        }
        if ledger.failures.count > maximumStoredFailures {
            ledger.failures = Array(ledger.failures.sorted().suffix(maximumStoredFailures))
        }
        // Counted from the later of `lastSeen` and `now`, so a stored lockout still running at
        // `now` is shortened to the maximum, never ended: counted from an impossibly old
        // `lastSeen` (a malformed record) it would end at a time already past.
        if let until = ledger.lockedUntil, let seen = ledger.lastSeen {
            let reference = now.isFinite ? max(seen, now) : seen
            if until - reference > policy.maximumLockout { ledger.lockedUntil = reference + policy.maximumLockout }
        }
        ledger.observe(now: now)
        return ledger
    }

    var isWellFormed: Bool {
        format == Self.currentFormat
            && (0...Self.maximumLockoutCount).contains(lockoutCount)
            && failures.allSatisfy(Self.isPlausibleTime)
            && (lockedUntil.map(Self.isPlausibleTime) ?? true)
            && (lastSeen.map(Self.isPlausibleTime) ?? true)
            && (lockedUntil == nil || lastSeen != nil)
            && failures.allSatisfy { $0 <= (lastSeen ?? -.infinity) }
    }

    /// Finite and within `maximumStoredTime` of 1970.
    static func isPlausibleTime(_ time: TimeInterval) -> Bool {
        time.isFinite && abs(time) <= maximumStoredTime
    }
}
