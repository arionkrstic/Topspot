import Crypto
import Foundation
import XCTest
@testable import TopspotSecurity

private func hex(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func key(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

final class NoiseTests: XCTestCase {
    private let prologue = Data("topspot-v1".utf8)

    private func pair(initiatorEphemeral: UInt8 = 3, responderEphemeral: UInt8 = 4)
        throws -> (NoiseKKHandshake, NoiseKKHandshake) {
        let initiator = try NoiseKKHandshake(role: .initiator, localStatic: key(1),
                                             remoteStatic: key(2).publicKey.rawRepresentation,
                                             prologue: prologue, ephemeral: key(initiatorEphemeral))
        let responder = try NoiseKKHandshake(role: .responder, localStatic: key(2),
                                             remoteStatic: key(1).publicKey.rawRepresentation,
                                             prologue: prologue, ephemeral: key(responderEphemeral))
        return (initiator, responder)
    }

    /// Vectors produced by the independent Python `noiseprotocol` 0.3.1 implementation
    /// with the same keys, prologue and payloads (see evidence/S1-noise-vectors.md).
    func testMatchesIndependentImplementationVectors() throws {
        var (initiator, responder) = try pair()
        let m1 = try initiator.writeFirst(payload: Data("hello".utf8))
        XCTAssertEqual(m1, hex("5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22c240cc8a2de9458394e620d25b5098df38c9adea31"))
        XCTAssertEqual(try responder.readFirst(m1), Data("hello".utf8))
        let (m2, responderTransport) = try responder.writeSecond(payload: Data("world".utf8))
        XCTAssertEqual(m2, hex("ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10bdda6541456aea70ed59a1341a9c07b1b5e471acac8"))
        let (payload, initiatorTransport) = try initiator.readSecond(m2)
        XCTAssertEqual(payload, Data("world".utf8))
        XCTAssertEqual(initiatorTransport.handshakeHash, hex("09567a1d32e96dd5c074d73217afa723343f6ddb1b2131723ce3c526b3d08fae"))
        XCTAssertEqual(responderTransport.handshakeHash, initiatorTransport.handshakeHash)

        var mac = initiatorTransport, phone = responderTransport
        let t1 = try mac.seal(Data("ping".utf8))
        XCTAssertEqual(t1, hex("9451051eb25cd1bc16d0b5e37d0b3f2183755172"))
        XCTAssertEqual(try phone.open(t1), Data("ping".utf8))
        let t2 = try phone.seal(Data("pong".utf8))
        XCTAssertEqual(t2, hex("6e4e30e27d255120700206e5382433346cd02fe7"))
        XCTAssertEqual(try mac.open(t2), Data("pong".utf8))
        XCTAssertEqual(try mac.seal(Data("ping2".utf8)), hex("d685fb446f38ce2e52560f79e6fa433d1cc2d8fc50"))
    }

    func testUnexpectedInitiatorIsRejected() throws {
        var impostor = try NoiseKKHandshake(role: .initiator, localStatic: key(9),
                                            remoteStatic: key(2).publicKey.rawRepresentation, prologue: prologue)
        var (_, responder) = try pair()
        let m1 = try impostor.writeFirst()
        XCTAssertThrowsError(try responder.readFirst(m1)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
    }

    func testUnexpectedResponderIsRejected() throws {
        var (initiator, _) = try pair()
        var impostor = try NoiseKKHandshake(role: .responder, localStatic: key(9),
                                            remoteStatic: key(1).publicKey.rawRepresentation, prologue: prologue)
        let m1 = try initiator.writeFirst()
        // The impostor cannot even read message 1, because `ss` uses the real responder key.
        XCTAssertThrowsError(try impostor.readFirst(m1))
    }

    func testPrologueMismatchFails() throws {
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: key(1),
                                             remoteStatic: key(2).publicKey.rawRepresentation, prologue: Data("other".utf8))
        var (_, responder) = try pair()
        XCTAssertThrowsError(try responder.readFirst(try initiator.writeFirst()))
    }

    func testTamperReplayAndReorderAreRejected() throws {
        var (initiator, responder) = try pair()
        _ = try responder.readFirst(try initiator.writeFirst())
        let (m2, phoneTransport) = try responder.writeSecond()
        let (_, macTransport) = try initiator.readSecond(m2)
        var mac = macTransport, phone = phoneTransport

        let a = try mac.seal(Data("first".utf8))
        let b = try mac.seal(Data("second".utf8))
        var flipped = a
        flipped[flipped.startIndex] ^= 0x01
        XCTAssertThrowsError(try phone.open(flipped)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertThrowsError(try phone.open(b), "out of order")
        XCTAssertEqual(try phone.open(a), Data("first".utf8), "a failed open does not advance the nonce")
        XCTAssertThrowsError(try phone.open(a), "replay")
        XCTAssertEqual(try phone.open(b), Data("second".utf8))
    }

    func testStateMisuseAndMalformedInput() throws {
        var (initiator, responder) = try pair()
        XCTAssertThrowsError(try initiator.readFirst(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        XCTAssertThrowsError(try responder.writeFirst()) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        XCTAssertThrowsError(try responder.readFirst(Data(repeating: 0, count: 10))) {
            XCTAssertEqual($0 as? NoiseError, .invalidMessage)
        }
        XCTAssertThrowsError(try NoiseKKHandshake(role: .initiator, localStatic: key(1), remoteStatic: Data([1, 2]), prologue: Data())) {
            XCTAssertEqual($0 as? NoiseError, .invalidKey)
        }
    }

    func testOversizeTransportMessagesAreRefused() throws {
        var (initiator, responder) = try pair()
        _ = try responder.readFirst(try initiator.writeFirst())
        let (m2, _) = try responder.writeSecond()
        var (_, mac) = try initiator.readSecond(m2)
        XCTAssertThrowsError(try mac.seal(Data(count: NoiseKK.maximumMessageLength))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
    }
}

final class PairingTests: XCTestCase {
    private func run(initiatorStatic: UInt8 = 1, responderStatic: UInt8 = 2)
        throws -> (PairingOutcome, PairingOutcome) {
        var mac = PairingInitiator(localStatic: key(initiatorStatic), ephemeral: key(5), nonce: Data(repeating: 7, count: 16))
        var phone = PairingResponder(localStatic: key(responderStatic), ephemeral: key(6), nonce: Data(repeating: 8, count: 16))
        let commitment = try mac.commit()
        let offer = try phone.respond(toCommitment: commitment)
        let (reveal, macOutcome) = try mac.reveal(after: offer)
        let phoneOutcome = try phone.finish(reveal: reveal)
        return (macOutcome, phoneOutcome)
    }

    func testBothSidesShowTheSameSixDigitCodeAndLearnEachOthersKey() throws {
        let (mac, phone) = try run()
        XCTAssertEqual(mac.code, phone.code)
        XCTAssertEqual(mac.code.count, 6)
        XCTAssertTrue(mac.code.allSatisfy(\.isNumber))
        XCTAssertEqual(mac.remoteStatic, key(2).publicKey.rawRepresentation)
        XCTAssertEqual(phone.remoteStatic, key(1).publicKey.rawRepresentation)
        try phone.verifyPeerConfirmation(mac.confirmation())
        try mac.verifyPeerConfirmation(phone.confirmation())
    }

    func testConfirmationsAreRoleBoundAndKeyBound() throws {
        let (mac, phone) = try run()
        XCTAssertThrowsError(try mac.verifyPeerConfirmation(mac.confirmation()), "reflected confirmation")
        let (other, _) = try run(initiatorStatic: 3)
        XCTAssertThrowsError(try phone.verifyPeerConfirmation(other.confirmation()))
    }

    func testRevealMustMatchCommitment() throws {
        var mac = PairingInitiator(localStatic: key(1), ephemeral: key(5), nonce: Data(repeating: 7, count: 16))
        var attacker = PairingInitiator(localStatic: key(9), ephemeral: key(10), nonce: Data(repeating: 7, count: 16))
        var phone = PairingResponder(localStatic: key(2), ephemeral: key(6))
        let offer = try phone.respond(toCommitment: try mac.commit())
        _ = try attacker.commit()
        let (substituted, _) = try attacker.reveal(after: offer)
        XCTAssertThrowsError(try phone.finish(reveal: substituted)) {
            XCTAssertEqual($0 as? PairingError, .commitmentMismatch)
        }
    }

    func testRelayedPairingShowsDifferentCodes() throws {
        // A man in the middle runs one exchange with each device. With his own keys the
        // two devices see different codes, so the user's comparison catches him.
        var mac = PairingInitiator(localStatic: key(1), ephemeral: key(5), nonce: Data(repeating: 7, count: 16))
        var phone = PairingResponder(localStatic: key(2), ephemeral: key(6), nonce: Data(repeating: 8, count: 16))
        var towardMac = PairingResponder(localStatic: key(20), ephemeral: key(21), nonce: Data(repeating: 9, count: 16))
        var towardPhone = PairingInitiator(localStatic: key(22), ephemeral: key(23), nonce: Data(repeating: 10, count: 16))

        let macCommit = try mac.commit()
        let fakeOffer = try towardMac.respond(toCommitment: macCommit)
        let (macReveal, macOutcome) = try mac.reveal(after: fakeOffer)
        _ = try towardMac.finish(reveal: macReveal)

        let phoneOffer = try phone.respond(toCommitment: try towardPhone.commit())
        let (fakeReveal, _) = try towardPhone.reveal(after: phoneOffer)
        let phoneOutcome = try phone.finish(reveal: fakeReveal)

        XCTAssertNotEqual(macOutcome.code, phoneOutcome.code)
        XCTAssertNotEqual(macOutcome.remoteStatic, key(2).publicKey.rawRepresentation)
    }

    func testMalformedAndOutOfOrderMessages() throws {
        var mac = PairingInitiator(localStatic: key(1))
        var phone = PairingResponder(localStatic: key(2))
        XCTAssertThrowsError(try mac.reveal(after: Data())) { XCTAssertEqual($0 as? PairingError, .wrongState) }
        XCTAssertThrowsError(try phone.finish(reveal: Data())) { XCTAssertEqual($0 as? PairingError, .wrongState) }
        XCTAssertThrowsError(try phone.respond(toCommitment: Data([1]))) { XCTAssertEqual($0 as? PairingError, .invalidMessage) }
        _ = try mac.commit()
        XCTAssertThrowsError(try mac.reveal(after: Data(repeating: 1, count: 12))) { XCTAssertEqual($0 as? PairingError, .invalidMessage) }
    }
}
