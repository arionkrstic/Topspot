import Crypto
import Foundation
import XCTest
import TopspotSecurity

final class PairingFlowTests: XCTestCase {
    private func outcomes() throws -> (PairingOutcome, PairingOutcome) {
        var mac = PairingInitiator(localStatic: Curve25519.KeyAgreement.PrivateKey())
        var phone = PairingResponder(localStatic: Curve25519.KeyAgreement.PrivateKey())
        let offer = try phone.respond(toCommitment: try mac.commit())
        let (reveal, macOutcome) = try mac.reveal(after: offer)
        return (macOutcome, try phone.finish(reveal: reveal))
    }

    private func tag(_ actions: [PairingConfirmation.Action]) -> Data? {
        for action in actions { if case .sendConfirmation(let data) = action { return data } }
        return nil
    }

    func testStoresOnlyAfterBothUsersConfirm() throws {
        let (macOutcome, phoneOutcome) = try outcomes()
        var mac = PairingConfirmation(outcome: macOutcome, now: 0)
        var phone = PairingConfirmation(outcome: phoneOutcome, now: 0)
        XCTAssertEqual(mac.state, .awaitingUser(code: phone.outcomeCodeForTest))

        let macTag = try XCTUnwrap(tag(mac.userAnswered(codesMatch: true, now: 5)))
        XCTAssertEqual(phone.receivedPeerConfirmation(macTag, now: 6), [], "held until the phone's user confirms")
        XCTAssertEqual(phone.state, .awaitingUser(code: phoneOutcome.code))

        let phoneActions = phone.userAnswered(codesMatch: true, now: 8)
        XCTAssertEqual(phoneActions.last, .store(remoteStatic: phoneOutcome.remoteStatic))
        let phoneTag = try XCTUnwrap(tag(phoneActions))
        XCTAssertEqual(mac.receivedPeerConfirmation(phoneTag, now: 9), [.store(remoteStatic: macOutcome.remoteStatic)])
        XCTAssertEqual(mac.state, .paired(remoteStatic: macOutcome.remoteStatic))
    }

    func testMismatchAbortsWithoutStoring() throws {
        let (macOutcome, _) = try outcomes()
        var mac = PairingConfirmation(outcome: macOutcome, now: 0)
        XCTAssertEqual(mac.userAnswered(codesMatch: false, now: 3), [.abort])
        XCTAssertEqual(mac.state, .failed(.codeMismatch))
    }

    func testForgedOrForeignConfirmationAborts() throws {
        let (macOutcome, _) = try outcomes()
        let (_, strangerPhone) = try outcomes()
        var mac = PairingConfirmation(outcome: macOutcome, now: 0)
        _ = mac.userAnswered(codesMatch: true, now: 1)
        XCTAssertEqual(mac.receivedPeerConfirmation(strangerPhone.confirmation(), now: 2), [.abort])
        XCTAssertEqual(mac.state, .failed(.badPeerConfirmation))
    }

    func testTimeoutAborts() throws {
        let (macOutcome, _) = try outcomes()
        var mac = PairingConfirmation(outcome: macOutcome, now: 0, timeout: 120)
        XCTAssertEqual(mac.tick(now: 119), [])
        XCTAssertEqual(mac.tick(now: 120), [.abort])
        XCTAssertEqual(mac.userAnswered(codesMatch: true, now: 121), [])
        XCTAssertEqual(mac.state, .failed(.timedOut))
    }

    func testWindowRequiresUserActionAndLimitsAttempts() {
        var window = PairingWindow()
        XCTAssertFalse(window.beginAttempt(now: 0), "closed until the user opens it")
        XCTAssertTrue(window.open(now: 10))
        XCTAssertTrue(window.beginAttempt(now: 11))
        XCTAssertTrue(window.beginAttempt(now: 12))
        XCTAssertTrue(window.beginAttempt(now: 13))
        XCTAssertFalse(window.beginAttempt(now: 14), "three attempts per window")
        XCTAssertFalse(window.isOpen(now: 130), "window expires after 120 s")
        XCTAssertTrue(window.open(now: 200))
        window.recordSuccess()
        XCTAssertFalse(window.beginAttempt(now: 201), "a completed pairing closes the window")
    }

    func testRepeatedFailuresLockPairing() {
        var window = PairingWindow()
        for t in 0..<5 { window.recordFailure(now: Double(t)) }
        XCTAssertTrue(window.isLocked(now: 5))
        XCTAssertFalse(window.open(now: 5))
        XCTAssertFalse(window.isLocked(now: 604))
        XCTAssertTrue(window.open(now: 604))
    }

    func testOldFailuresAgeOut() {
        var window = PairingWindow()
        for t in 0..<4 { window.recordFailure(now: Double(t)) }
        window.recordFailure(now: 700)
        XCTAssertFalse(window.isLocked(now: 701))
    }
}

private extension PairingConfirmation {
    var outcomeCodeForTest: String {
        if case .awaitingUser(let code) = state { return code }
        return ""
    }
}
