import Crypto
import Foundation
import XCTest
import TopspotSecurity

/// Q1 coverage: the branches of `PairingWindow` and `PairingConfirmation` the other pairing tests
/// do not reach. The policy accessors, a lockout that closes an open window, the attempt budget at
/// the window's edge, a deadline passing at each step of the confirmation, events after it ended,
/// a non-finite clock, and how a confirmation's failures feed the persistent `PairingLedger`
/// (docs/SECURITY.md gap 4). Every time is a fixed value; nothing reads a real clock.
final class PairingFlowCoverageTests: XCTestCase {
    private let t0: TimeInterval = 1_800_000_000

    /// One real pairing exchange: the Mac's and the iPhone's outcomes, which share a code.
    private func pfcOutcomes() throws -> (mac: PairingOutcome, phone: PairingOutcome) {
        var mac = PairingInitiator(localStatic: Curve25519.KeyAgreement.PrivateKey())
        var phone = PairingResponder(localStatic: Curve25519.KeyAgreement.PrivateKey())
        let offer = try phone.respond(toCommitment: try mac.commit())
        let (reveal, macOutcome) = try mac.reveal(after: offer)
        return (macOutcome, try phone.finish(reveal: reveal))
    }

    private func pfcStores(_ actions: [PairingConfirmation.Action]) -> Bool {
        actions.contains { action in
            if case .store = action { return true }
            return false
        }
    }

    // MARK: - PairingWindow: policy accessors

    /// The window's `failureLimit`, `failureSpan` and `lockout` read and write its ledger policy,
    /// and the ledger then locks by that policy: the limit, the span failures count within, the
    /// first lockout and its doubling.
    func testPolicyAccessorsReadAndWriteTheLedgerPolicy() {
        var window = PairingWindow()
        XCTAssertEqual(window.failureLimit, 5)
        XCTAssertEqual(window.failureSpan, 600)
        XCTAssertEqual(window.lockout, 600)
        XCTAssertNil(window.lockedUntil)
        XCTAssertEqual(window.remainingLockout(now: t0), 0)

        window.failureLimit = 2
        window.failureSpan = 50
        window.lockout = 30
        XCTAssertEqual(window.policy.failureLimit, 2)
        XCTAssertEqual(window.policy.failureSpan, 50)
        XCTAssertEqual(window.policy.lockout, 30)
        XCTAssertEqual(window.failureLimit, 2)
        XCTAssertEqual(window.failureSpan, 50)
        XCTAssertEqual(window.lockout, 30)

        // Two failures more than the span apart never lock.
        window.recordFailure(now: t0)
        window.recordFailure(now: t0 + 60)
        XCTAssertFalse(window.isLocked(now: t0 + 60))
        XCTAssertNil(window.lockedUntil)

        // A second within the span: the first lockout, 30 s.
        window.recordFailure(now: t0 + 70)
        XCTAssertTrue(window.isLocked(now: t0 + 70))
        XCTAssertEqual(window.lockedUntil, t0 + 100)
        XCTAssertEqual(window.remainingLockout(now: t0 + 70), 30)
        XCTAssertFalse(window.open(now: t0 + 99))
        XCTAssertTrue(window.open(now: t0 + 100))

        // The next lockout doubles to 60 s.
        window.recordFailure(now: t0 + 110)
        window.recordFailure(now: t0 + 111)
        XCTAssertEqual(window.lockedUntil, t0 + 171)
        XCTAssertEqual(window.ledger.lockoutCount, 2)
    }

    /// Two windows are equal exactly when their settings, window and ledger are.
    func testWindowsCompareByEverythingTheyHold() {
        let fresh = PairingWindow()
        var opened = PairingWindow()
        XCTAssertEqual(fresh, opened)
        XCTAssertTrue(opened.open(now: t0))
        XCTAssertNotEqual(fresh, opened)
        var other = PairingWindow()
        XCTAssertTrue(other.open(now: t0))
        XCTAssertEqual(other, opened)
        other.attemptsPerWindow = 1
        XCTAssertNotEqual(other, opened)
    }

    // MARK: - PairingWindow: open, attempts and lockout together

    /// The failure that starts a lockout closes an open window. The lockout ending does not
    /// reopen it: a new pairing needs the user again.
    func testALockoutClosesAnOpenWindowUntilTheUserOpensItAgain() {
        var window = PairingWindow()
        XCTAssertTrue(window.open(now: t0))
        for second in 0..<4 {
            window.recordFailure(now: t0 + Double(second))
            XCTAssertTrue(window.isOpen(now: t0 + Double(second)), "failure \(second + 1) of 5 leaves it open")
        }
        window.recordFailure(now: t0 + 4)
        XCTAssertNil(window.openUntil, "the window is closed, not just masked by the lock")
        XCTAssertFalse(window.isOpen(now: t0 + 4))
        XCTAssertFalse(window.beginAttempt(now: t0 + 4))
        XCTAssertFalse(window.isOpen(now: t0 + 605), "still closed after the lockout ends")
        XCTAssertFalse(window.beginAttempt(now: t0 + 605))
        XCTAssertTrue(window.open(now: t0 + 605))
        XCTAssertTrue(window.beginAttempt(now: t0 + 606))
    }

    /// The window's last instant is excluded, and reopening it resets the attempt budget.
    func testTheWindowEdgeAndReopeningResetTheAttemptBudget() {
        var window = PairingWindow()
        XCTAssertTrue(window.open(now: t0))
        XCTAssertEqual(window.openUntil, t0 + 120)
        XCTAssertTrue(window.beginAttempt(now: t0 + 119.5))
        XCTAssertEqual(window.attemptsInWindow, 1)
        XCTAssertFalse(window.beginAttempt(now: t0 + 120), "closed at its end")
        XCTAssertEqual(window.attemptsInWindow, 1, "a refused attempt is not counted")

        XCTAssertTrue(window.open(now: t0 + 200))
        XCTAssertEqual(window.attemptsInWindow, 0)
        for _ in 0..<3 { XCTAssertTrue(window.beginAttempt(now: t0 + 201)) }
        XCTAssertFalse(window.beginAttempt(now: t0 + 201))
        XCTAssertTrue(window.open(now: t0 + 202), "the user may open a new window")
        XCTAssertTrue(window.beginAttempt(now: t0 + 202))

        window.close()
        XCTAssertNil(window.openUntil)
        XCTAssertFalse(window.beginAttempt(now: t0 + 203))
    }

    /// A clock reading that is not finite cannot open a window that never ends, and refuses
    /// attempts on an open one. Before the fix `open(now: .infinity)` returned true and the window
    /// stayed open at every later time.
    func testANonFiniteClockOpensNoWindow() {
        var window = PairingWindow()
        XCTAssertFalse(window.open(now: .infinity))
        XCTAssertNil(window.openUntil)
        XCTAssertFalse(window.isOpen(now: t0))
        XCTAssertFalse(window.beginAttempt(now: t0))
        XCTAssertFalse(window.open(now: .nan))
        XCTAssertFalse(window.open(now: -.infinity))
        XCTAssertNil(window.openUntil)

        var endless = PairingWindow()
        endless.windowLength = .infinity
        XCTAssertFalse(endless.open(now: t0), "an endless window length opens nothing either")

        XCTAssertTrue(window.open(now: t0))
        XCTAssertFalse(window.isOpen(now: .nan))
        XCTAssertFalse(window.beginAttempt(now: .nan))
        XCTAssertFalse(window.isOpen(now: .infinity))
        XCTAssertEqual(window.attemptsInWindow, 0)
        XCTAssertTrue(window.beginAttempt(now: t0 + 1))
    }

    // MARK: - PairingConfirmation: the deadline at each step

    /// The user answers at or after the deadline: a timeout, whatever the answer.
    func testAnAnswerAtTheDeadlineTimesOut() throws {
        let (mac, _) = try pfcOutcomes()
        for codesMatch in [true, false] {
            var late = PairingConfirmation(outcome: mac, now: 10, timeout: 30)
            XCTAssertEqual(late.userAnswered(codesMatch: codesMatch, now: 40), [.abort])
            XCTAssertEqual(late.state, .failed(.timedOut), "codes match: \(codesMatch)")
            XCTAssertTrue(late.isFinished)
        }
        var justInTime = PairingConfirmation(outcome: mac, now: 10, timeout: 30)
        XCTAssertEqual(justInTime.userAnswered(codesMatch: true, now: 39.999), [.sendConfirmation(mac.confirmation())])
        XCTAssertEqual(justInTime.state, .awaitingPeer)
        XCTAssertFalse(justInTime.isFinished)
    }

    /// A peer confirmation arriving at the deadline aborts, before the user answered or after,
    /// and even the genuine tag stores nothing.
    func testAPeerConfirmationAtTheDeadlineTimesOutAndStoresNothing() throws {
        let (mac, phone) = try pfcOutcomes()
        let genuine = phone.confirmation()

        var beforeUser = PairingConfirmation(outcome: mac, now: 0, timeout: 20)
        XCTAssertEqual(beforeUser.receivedPeerConfirmation(genuine, now: 20), [.abort])
        XCTAssertEqual(beforeUser.state, .failed(.timedOut))

        var afterUser = PairingConfirmation(outcome: mac, now: 0, timeout: 20)
        XCTAssertEqual(afterUser.userAnswered(codesMatch: true, now: 5), [.sendConfirmation(mac.confirmation())])
        let late = afterUser.receivedPeerConfirmation(genuine, now: 25)
        XCTAssertEqual(late, [.abort])
        XCTAssertFalse(pfcStores(late))
        XCTAssertEqual(afterUser.state, .failed(.timedOut))
        XCTAssertEqual(afterUser.tick(now: 30), [], "aborted once")
    }

    /// A held peer tag is dropped when the deadline passes: the user's later answer does nothing.
    func testAHeldTagIsDroppedWhenTheDeadlinePasses() throws {
        let (mac, phone) = try pfcOutcomes()
        var confirmation = PairingConfirmation(outcome: mac, now: 0, timeout: 20)
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 1), [], "held")
        XCTAssertEqual(confirmation.tick(now: 19), [])
        XCTAssertEqual(confirmation.tick(now: 20), [.abort])
        XCTAssertEqual(confirmation.userAnswered(codesMatch: true, now: 21), [])
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 22), [])
        XCTAssertEqual(confirmation.state, .failed(.timedOut))
    }

    /// Once paired, nothing changes the outcome: a repeated or forged tag, a second answer, or
    /// the deadline passing.
    func testAPairedConfirmationIgnoresEverythingAfter() throws {
        let (mac, phone) = try pfcOutcomes()
        let (_, stranger) = try pfcOutcomes()
        var confirmation = PairingConfirmation(outcome: mac, now: 0, timeout: 20)
        _ = confirmation.userAnswered(codesMatch: true, now: 1)
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 2), [.store(remoteStatic: mac.remoteStatic)])
        let paired = PairingConfirmation.State.paired(remoteStatic: mac.remoteStatic)
        XCTAssertEqual(confirmation.state, paired)
        XCTAssertTrue(confirmation.isFinished)

        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 3), [])
        XCTAssertEqual(confirmation.receivedPeerConfirmation(stranger.confirmation(), now: 4), [])
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 50), [], "no timeout once finished")
        XCTAssertEqual(confirmation.userAnswered(codesMatch: false, now: 5), [])
        XCTAssertEqual(confirmation.tick(now: 100), [])
        XCTAssertEqual(confirmation.state, paired)
    }

    /// Once failed, nothing revives it: the genuine tag, a match or a tick.
    func testAFailedConfirmationIgnoresEverythingAfter() throws {
        let (mac, phone) = try pfcOutcomes()
        var confirmation = PairingConfirmation(outcome: mac, now: 0)
        XCTAssertEqual(confirmation.userAnswered(codesMatch: false, now: 1), [.abort])
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 2), [])
        XCTAssertEqual(confirmation.userAnswered(codesMatch: true, now: 3), [])
        XCTAssertEqual(confirmation.tick(now: 500), [])
        XCTAssertEqual(confirmation.state, .failed(.codeMismatch))
    }

    /// A second answer while waiting for the peer does nothing; the peer's tag then pairs.
    func testASecondAnswerWhileWaitingForThePeerIsIgnored() throws {
        let (mac, phone) = try pfcOutcomes()
        var confirmation = PairingConfirmation(outcome: mac, now: 0)
        XCTAssertEqual(confirmation.userAnswered(codesMatch: true, now: 1), [.sendConfirmation(mac.confirmation())])
        XCTAssertEqual(confirmation.userAnswered(codesMatch: false, now: 2), [], "already answered")
        XCTAssertEqual(confirmation.state, .awaitingPeer)
        XCTAssertEqual(confirmation.receivedPeerConfirmation(phone.confirmation(), now: 3), [.store(remoteStatic: mac.remoteStatic)])
    }

    /// A clock or timeout that is not finite fails closed. Before the fix a NaN `now` at creation,
    /// or an infinite timeout, made a deadline that never came due, and a NaN reading at any step
    /// skipped the deadline check.
    func testANonFiniteClockOrTimeoutFailsClosed() throws {
        let (mac, phone) = try pfcOutcomes()

        var nanStart = PairingConfirmation(outcome: mac, now: .nan)
        XCTAssertEqual(nanStart.userAnswered(codesMatch: true, now: 1), [.abort])
        XCTAssertEqual(nanStart.state, .failed(.timedOut))

        var endless = PairingConfirmation(outcome: mac, now: 0, timeout: .infinity)
        XCTAssertEqual(endless.tick(now: 1), [.abort])
        XCTAssertEqual(endless.state, .failed(.timedOut))

        var nanTimeout = PairingConfirmation(outcome: mac, now: 0, timeout: .nan)
        XCTAssertEqual(nanTimeout.receivedPeerConfirmation(phone.confirmation(), now: 1), [.abort])

        var nanAnswer = PairingConfirmation(outcome: mac, now: 0)
        XCTAssertEqual(nanAnswer.userAnswered(codesMatch: true, now: .nan), [.abort])
        XCTAssertEqual(nanAnswer.state, .failed(.timedOut))

        var nanTag = PairingConfirmation(outcome: mac, now: 0)
        _ = nanTag.userAnswered(codesMatch: true, now: 1)
        let late = nanTag.receivedPeerConfirmation(phone.confirmation(), now: .nan)
        XCTAssertEqual(late, [.abort])
        XCTAssertFalse(pfcStores(late))

        var nanTick = PairingConfirmation(outcome: mac, now: 0)
        XCTAssertEqual(nanTick.tick(now: .nan), [.abort])

        // Finite readings are unchanged.
        var normal = PairingConfirmation(outcome: mac, now: 0)
        XCTAssertEqual(normal.tick(now: 119.999), [])
        XCTAssertFalse(normal.isFinished)
    }

    // MARK: - Confirmation failures and the persistent ledger (gap 4)

    /// The app records each failed confirmation in the window, whichever way it failed. The fifth
    /// within ten minutes locks pairing for 600 s across windows; a completed pairing after the
    /// lockout clears the failures and the escalation, and closes the window.
    func testConfirmationFailuresLockPairingAndASuccessResetsTheLedger() throws {
        var window = PairingWindow()
        let (_, stranger) = try pfcOutcomes()
        var now = t0
        for attempt in 0..<5 {
            if attempt % 3 == 0 { XCTAssertTrue(window.open(now: now), "attempt \(attempt + 1)") }
            XCTAssertTrue(window.beginAttempt(now: now), "attempt \(attempt + 1)")
            let (mac, _) = try pfcOutcomes()
            var confirmation = PairingConfirmation(outcome: mac, now: now, timeout: 30)
            let actions: [PairingConfirmation.Action]
            switch attempt % 3 {
            case 0: actions = confirmation.userAnswered(codesMatch: false, now: now + 1)
            case 1:
                _ = confirmation.userAnswered(codesMatch: true, now: now + 1)
                actions = confirmation.receivedPeerConfirmation(stranger.confirmation(), now: now + 2)
            default: actions = confirmation.tick(now: now + 30)
            }
            XCTAssertEqual(actions.last, .abort, "attempt \(attempt + 1)")
            XCTAssertTrue(confirmation.isFinished)
            window.recordFailure(now: now + 30)
            now += 40
        }
        let lockedAt = now - 40 + 30
        XCTAssertTrue(window.isLocked(now: lockedAt))
        XCTAssertEqual(window.remainingLockout(now: lockedAt), 600)
        XCTAssertFalse(window.open(now: lockedAt + 599))
        XCTAssertFalse(window.beginAttempt(now: lockedAt + 599))

        now = lockedAt + 600
        XCTAssertTrue(window.open(now: now))
        XCTAssertTrue(window.beginAttempt(now: now))
        let (mac, phone) = try pfcOutcomes()
        var confirmation = PairingConfirmation(outcome: mac, now: now)
        _ = confirmation.userAnswered(codesMatch: true, now: now + 1)
        XCTAssertTrue(pfcStores(confirmation.receivedPeerConfirmation(phone.confirmation(), now: now + 2)))
        window.recordSuccess()
        XCTAssertEqual(window.ledger.failures, [])
        XCTAssertEqual(window.ledger.lockoutCount, 0)
        XCTAssertFalse(window.isOpen(now: now + 3), "a second device needs the user again")
        XCTAssertFalse(window.beginAttempt(now: now + 3))
    }
}
