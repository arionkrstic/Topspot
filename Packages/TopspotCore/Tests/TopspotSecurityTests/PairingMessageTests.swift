import Crypto
import Foundation
import XCTest
import TopspotSecurity

final class PairingMessageTests: XCTestCase {
    func testFullPairingOverEncodedMessages() throws {
        var mac = PairingInitiator(localStatic: Curve25519.KeyAgreement.PrivateKey())
        var phone = PairingResponder(localStatic: Curve25519.KeyAgreement.PrivateKey())

        let wire1 = PairingMessage.commit(try mac.commit()).encoded()
        XCTAssertTrue(PairingMessage.isPairing(wire1))
        guard case .commit(let commitment) = try PairingMessage(decoding: wire1) else { return XCTFail() }

        let wire2 = PairingMessage.offer(try phone.respond(toCommitment: commitment)).encoded()
        guard case .offer(let offer) = try PairingMessage(decoding: wire2) else { return XCTFail() }

        let (reveal, macOutcome) = try mac.reveal(after: offer)
        guard case .reveal(let revealed) = try PairingMessage(decoding: PairingMessage.reveal(reveal).encoded()) else { return XCTFail() }
        let phoneOutcome = try phone.finish(reveal: revealed)
        XCTAssertEqual(macOutcome.code, phoneOutcome.code)

        guard case .confirm(let tag) = try PairingMessage(decoding: PairingMessage.confirm(macOutcome.confirmation()).encoded()) else {
            return XCTFail()
        }
        XCTAssertNoThrow(try phoneOutcome.verifyPeerConfirmation(tag))
    }

    func testRejectsWrongLengthsAndUnknownKinds() {
        XCTAssertThrowsError(try PairingMessage(decoding: Data()))
        XCTAssertThrowsError(try PairingMessage(decoding: Data([4]) + Data(count: 31)))
        XCTAssertThrowsError(try PairingMessage(decoding: Data([5]) + Data(count: 81)))
        XCTAssertThrowsError(try PairingMessage(decoding: Data([8, 0])))
        XCTAssertThrowsError(try PairingMessage(decoding: Data([9])))
        XCTAssertEqual(try PairingMessage(decoding: Data([8])), .abort)
    }

    func testSessionEnvelopesAreNotPairing() {
        XCTAssertFalse(PairingMessage.isPairing(Data([1, 2, 3])))
        XCTAssertFalse(PairingMessage.isPairing(Data([3])))
        XCTAssertFalse(PairingMessage.isPairing(Data()))
    }
}
