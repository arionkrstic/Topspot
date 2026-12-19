import Foundation

/// When a gateway will accept new pairings. Pairing is only possible after the user
/// opens a short window on the iPhone, a window allows a few attempts, and repeated
/// failures lock pairing for a while, longer each time. This bounds how many
/// one-in-a-million guesses a nearby attacker gets.
///
/// Failures and lockouts live in `ledger`, which the app persists (docs/SECURITY.md gap 4):
/// create the window from `DeviceStore.pairingLedger(now:)` and save `ledger` after `open`,
/// `beginAttempt`, `recordFailure` and `recordSuccess`. Pass wall-clock time
/// (`Date().timeIntervalSince1970`) as `now`, since uptime restarts at boot.
public struct PairingWindow: Equatable, Sendable {
    public var windowLength: TimeInterval = 120
    public var attemptsPerWindow = 3
    public var policy: PairingLedger.Policy

    public private(set) var openUntil: TimeInterval?
    public private(set) var attemptsInWindow = 0
    public private(set) var ledger: PairingLedger

    public init(ledger: PairingLedger = PairingLedger(), policy: PairingLedger.Policy = PairingLedger.Policy()) {
        self.ledger = ledger
        self.policy = policy
    }

    public var failureLimit: Int { get { policy.failureLimit } set { policy.failureLimit = newValue } }
    public var failureSpan: TimeInterval { get { policy.failureSpan } set { policy.failureSpan = newValue } }
    /// The first lockout; later ones double up to `policy.maximumLockout`.
    public var lockout: TimeInterval { get { policy.lockout } set { policy.lockout = newValue } }
    public var lockedUntil: TimeInterval? { ledger.lockedUntil }

    public func isLocked(now: TimeInterval) -> Bool { ledger.isLocked(now: now) }

    public func remainingLockout(now: TimeInterval) -> TimeInterval { ledger.remainingLockout(now: now) }

    /// The user asked to pair a new device. Returns false while locked.
    public mutating func open(now: TimeInterval) -> Bool {
        observe(now)
        // A window that never ends must not open: before this check `open(now: .infinity)` (or an
        // infinite `windowLength`) left pairing open for every later time until the user or a
        // success closed it. Fails closed (PairingFlowCoverageTests.testANonFiniteClockOpensNoWindow).
        let until = now + windowLength
        guard until.isFinite, !isLocked(now: now) else { return false }
        openUntil = until
        attemptsInWindow = 0
        return true
    }

    public mutating func close() { openUntil = nil }

    /// Like the lockout, an open window is not extended by the clock going back.
    public func isOpen(now: TimeInterval) -> Bool {
        guard let until = openUntil else { return false }
        let reference = max(now, ledger.lastSeen ?? now)
        return reference < until && !isLocked(now: now)
    }

    /// A device started a pairing exchange. Returns false if it must be refused.
    public mutating func beginAttempt(now: TimeInterval) -> Bool {
        observe(now)
        guard isOpen(now: now), attemptsInWindow < attemptsPerWindow else { return false }
        attemptsInWindow += 1
        return true
    }

    /// A code mismatch, bad commitment, bad confirmation or timeout.
    public mutating func recordFailure(now: TimeInterval) {
        observe(now)
        ledger.recordFailure(now: now, policy: policy)
        if ledger.isLocked(now: now) { openUntil = nil }
    }

    /// A pairing completed; the window closes so a second device needs a new user action.
    public mutating func recordSuccess() {
        openUntil = nil
        ledger.recordSuccess()
    }

    /// Moves the open window back with the ledger when the clock went back.
    private mutating func observe(_ now: TimeInterval) {
        let shift = ledger.observe(now: now)
        if shift < 0, let until = openUntil { openUntil = until + shift }
    }
}

/// The two-screen confirmation after `PairingInitiator`/`PairingResponder` derive a code.
/// The peer's key is stored only when this user confirmed the code and the peer's
/// confirmation verified. A peer confirmation arriving first is held, not acted on.
public struct PairingConfirmation {
    public enum State: Equatable {
        case awaitingUser(code: String)
        case awaitingPeer
        case paired(remoteStatic: Data)
        case failed(PairingFailure)
    }

    public enum PairingFailure: Equatable, Sendable {
        case codeMismatch
        case badPeerConfirmation
        case timedOut
    }

    public enum Action: Equatable {
        /// Send this side's confirmation tag to the peer.
        case sendConfirmation(Data)
        /// Persist the peer's static key (Keychain) and mark it paired.
        case store(remoteStatic: Data)
        /// Tell the peer pairing failed and discard all pairing state.
        case abort
    }

    public private(set) var state: State
    private let outcome: PairingOutcome
    private let deadline: TimeInterval
    private var heldPeerTag: Data?

    public init(outcome: PairingOutcome, now: TimeInterval, timeout: TimeInterval = 120) {
        self.outcome = outcome
        // A deadline that is not finite (a NaN or infinite `now` or `timeout`) never came due, so
        // the confirmation could wait forever. It counts as already passed instead: the first
        // event aborts (PairingFlowCoverageTests.testANonFiniteClockOrTimeoutFailsClosed).
        let end = now + timeout
        deadline = end.isFinite ? end : -.infinity
        state = .awaitingUser(code: outcome.code)
    }

    public mutating func userAnswered(codesMatch: Bool, now: TimeInterval) -> [Action] {
        guard case .awaitingUser = state else { return [] }
        if isPastDeadline(now) { return fail(.timedOut) }
        guard codesMatch else { return fail(.codeMismatch) }
        state = .awaitingPeer
        var actions: [Action] = [.sendConfirmation(outcome.confirmation())]
        if let tag = heldPeerTag {
            heldPeerTag = nil
            actions += verify(tag)
        }
        return actions
    }

    public mutating func receivedPeerConfirmation(_ tag: Data, now: TimeInterval) -> [Action] {
        if isPastDeadline(now), !isFinished { return fail(.timedOut) }
        switch state {
        case .awaitingUser:
            guard heldPeerTag == nil else { return fail(.badPeerConfirmation) }
            heldPeerTag = tag
            return []
        case .awaitingPeer:
            return verify(tag)
        case .paired, .failed:
            return []
        }
    }

    public mutating func tick(now: TimeInterval) -> [Action] {
        guard !isFinished, isPastDeadline(now) else { return [] }
        return fail(.timedOut)
    }

    public var isFinished: Bool { switch state { case .paired, .failed: return true; default: return false } }

    /// `now >= deadline`, except that a NaN `now` also counts as past it: `nan >= deadline` is
    /// false, so a NaN reading never timed out and let a late answer through. Fails closed.
    private func isPastDeadline(_ now: TimeInterval) -> Bool { !(now < deadline) }

    private mutating func verify(_ tag: Data) -> [Action] {
        do {
            try outcome.verifyPeerConfirmation(tag)
            state = .paired(remoteStatic: outcome.remoteStatic)
            return [.store(remoteStatic: outcome.remoteStatic)]
        } catch { return fail(.badPeerConfirmation) }
    }

    private mutating func fail(_ reason: PairingFailure) -> [Action] {
        state = .failed(reason)
        heldPeerTag = nil
        return [.abort]
    }
}
