import Foundation

/// When a gateway will accept new pairings. Pairing is only possible after the user
/// opens a short window on the iPhone, a window allows a few attempts, and repeated
/// failures lock pairing for a while. This bounds how many one-in-a-million guesses a
/// nearby attacker gets.
public struct PairingWindow: Equatable, Sendable {
    public var windowLength: TimeInterval = 120
    public var attemptsPerWindow = 3
    public var failureLimit = 5
    public var failureSpan: TimeInterval = 600
    public var lockout: TimeInterval = 600

    public private(set) var openUntil: TimeInterval?
    public private(set) var attemptsInWindow = 0
    public private(set) var lockedUntil: TimeInterval?
    private var failures: [TimeInterval] = []

    public init() {}

    public func isLocked(now: TimeInterval) -> Bool { (lockedUntil ?? -.infinity) > now }

    /// The user asked to pair a new device. Returns false while locked.
    public mutating func open(now: TimeInterval) -> Bool {
        guard !isLocked(now: now) else { return false }
        openUntil = now + windowLength
        attemptsInWindow = 0
        return true
    }

    public mutating func close() { openUntil = nil }

    public func isOpen(now: TimeInterval) -> Bool {
        guard let until = openUntil else { return false }
        return now < until && !isLocked(now: now)
    }

    /// A device started a pairing exchange. Returns false if it must be refused.
    public mutating func beginAttempt(now: TimeInterval) -> Bool {
        guard isOpen(now: now), attemptsInWindow < attemptsPerWindow else { return false }
        attemptsInWindow += 1
        return true
    }

    /// A code mismatch, bad commitment, bad confirmation or timeout.
    public mutating func recordFailure(now: TimeInterval) {
        failures = failures.filter { now - $0 < failureSpan } + [now]
        if failures.count >= failureLimit {
            lockedUntil = now + lockout
            openUntil = nil
            failures = []
        }
    }

    /// A pairing completed; the window closes so a second device needs a new user action.
    public mutating func recordSuccess() {
        openUntil = nil
        failures = []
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
        deadline = now + timeout
        state = .awaitingUser(code: outcome.code)
    }

    public mutating func userAnswered(codesMatch: Bool, now: TimeInterval) -> [Action] {
        guard case .awaitingUser = state else { return [] }
        if now >= deadline { return fail(.timedOut) }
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
        if now >= deadline, !isFinished { return fail(.timedOut) }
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
        guard !isFinished, now >= deadline else { return [] }
        return fail(.timedOut)
    }

    public var isFinished: Bool {
        switch state {
        case .paired, .failed: return true
        default: return false
        }
    }

    private mutating func verify(_ tag: Data) -> [Action] {
        do {
            try outcome.verifyPeerConfirmation(tag)
            state = .paired(remoteStatic: outcome.remoteStatic)
            return [.store(remoteStatic: outcome.remoteStatic)]
        } catch {
            return fail(.badPeerConfirmation)
        }
    }

    private mutating func fail(_ reason: PairingFailure) -> [Action] {
        state = .failed(reason)
        heldPeerTag = nil
        return [.abort]
    }
}
