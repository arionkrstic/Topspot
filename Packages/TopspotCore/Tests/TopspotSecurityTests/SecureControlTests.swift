import Crypto
import Foundation
import XCTest
import TopspotCore
@testable import TopspotSecurity

final class SecureControlTests: XCTestCase {
    private let mac = DeviceIdentity()
    private let otherMac = DeviceIdentity()
    private let phone = DeviceIdentity()

    private func established() throws -> (SecureControlInitiator, SecureControlResponder) {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [otherMac.publicKey, mac.publicKey])
        guard case .reply(let reply) = try gateway.receive(try client.start()) else {
            throw SecureControlError.unexpectedMessage
        }
        XCTAssertNil(try client.receive(reply))
        return (client, gateway)
    }

    func testControlMessagesTravelEncryptedAfterHandshake() throws {
        var (client, gateway) = try established()
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)
        XCTAssertEqual(gateway.peer, mac.peerID, "gateway identified which paired Mac connected")
        XCTAssertEqual(client.sessionHash, gateway.sessionHash)

        let proposal = try ControlCodec.encode(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi)))
        let sealed = try client.seal(proposal)
        XCTAssertNil(sealed.range(of: proposal), "plaintext must not appear on the air")
        XCTAssertEqual(try gateway.receive(sealed), .control(proposal))

        let answer = try ControlCodec.encode(.modeDecision(ModeDecision(proposalID: 1, accepted: true)))
        XCTAssertEqual(try client.receive(try gateway.seal(answer)), answer)
    }

    func testUnpairedMacIsRefused() throws {
        var stranger = try SecureControlInitiator(identity: DeviceIdentity(), peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        XCTAssertThrowsError(try gateway.receive(try stranger.start())) {
            XCTAssertEqual($0 as? SecureControlError, .unknownPeer)
        }
        XCTAssertFalse(gateway.isEstablished)
    }

    func testWrongPhoneIsRefused() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var impostor = SecureControlResponder(identity: DeviceIdentity(), pairedPublicKeys: [mac.publicKey])
        XCTAssertThrowsError(try impostor.receive(try client.start()))
    }

    func testNothingButTheHandshakeIsAcceptedBeforeEstablishment() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        let plaintext = Data([3]) + (try ControlCodec.encode(.goodbye))
        XCTAssertThrowsError(try gateway.receive(plaintext)) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
        XCTAssertThrowsError(try client.receive(plaintext)) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
        XCTAssertThrowsError(try client.seal(Data([1]))) { XCTAssertEqual($0 as? SecureControlError, .notEstablished) }
        XCTAssertThrowsError(try gateway.receive(Data([9, 1, 2]))) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
    }

    func testTamperedOrReplayedControlIsRejected() throws {
        var (client, gateway) = try established()
        let sealed = try client.seal(try ControlCodec.encode(.goodbye))
        var tampered = sealed
        tampered[tampered.index(before: tampered.endIndex)] ^= 0x80
        XCTAssertThrowsError(try gateway.receive(tampered)) { XCTAssertEqual($0 as? SecureControlError, .decryptFailed) }
        _ = try gateway.receive(sealed)
        XCTAssertThrowsError(try gateway.receive(sealed), "replay") { XCTAssertEqual($0 as? SecureControlError, .decryptFailed) }
    }

    func testSecondHandshakeOnEstablishedLinkIsRejected() throws {
        var (_, gateway) = try established()
        var again = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        XCTAssertThrowsError(try gateway.receive(try again.start())) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
    }

    // MARK: Revocation of a live session (docs/SECURITY.md gap 7)

    func testRemovingTheConnectedMacEndsTheGatewaySession() throws {
        var (client, gateway) = try established()
        XCTAssertEqual(gateway.replaceAllowedKeys([otherMac.publicKey]), .ended(mac.peerID))
        XCTAssertFalse(gateway.isEstablished)
        XCTAssertTrue(gateway.isRevoked)
        XCTAssertNil(gateway.sessionHash, "nothing can be bound to the ended session")
        XCTAssertEqual(gateway.peer, mac.peerID, "the app still learns which Mac it was")
        XCTAssertThrowsError(try gateway.receive(try client.seal(Data([1])))) {
            XCTAssertEqual($0 as? SecureControlError, .revoked)
        }
        XCTAssertThrowsError(try gateway.seal(Data([1]))) { XCTAssertEqual($0 as? SecureControlError, .revoked) }
        var again = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        XCTAssertThrowsError(try gateway.receive(try again.start()), "a revoked link takes no new handshake") {
            XCTAssertEqual($0 as? SecureControlError, .revoked)
        }
        // Restoring the key does not revive the ended session.
        XCTAssertEqual(gateway.replaceAllowedKeys([mac.publicKey]), .ended(mac.peerID))
        XCTAssertFalse(gateway.isEstablished)
    }

    func testRemovingAnotherMacLeavesTheSessionUp() throws {
        var (client, gateway) = try established()
        XCTAssertEqual(gateway.replaceAllowedKeys([mac.publicKey]), .unaffected)
        XCTAssertTrue(gateway.isEstablished)
        XCTAssertEqual(try gateway.receive(try client.seal(Data([7]))), .control(Data([7])))
        XCTAssertEqual(try client.receive(try gateway.seal(Data([8]))), Data([8]))
    }

    func testKeysReplacedBeforeTheHandshakeDecideWhoMayConnect() throws {
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        XCTAssertEqual(gateway.replaceAllowedKeys([otherMac.publicKey]), .unaffected)
        var removed = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        XCTAssertThrowsError(try gateway.receive(try removed.start())) {
            XCTAssertEqual($0 as? SecureControlError, .unknownPeer)
        }
        var added = try SecureControlInitiator(identity: otherMac, peerPublicKey: phone.publicKey)
        guard case .reply = try gateway.receive(try added.start()) else { return XCTFail("newly allowed Mac refused") }
        XCTAssertEqual(gateway.peer, otherMac.peerID)
    }

    func testSmallOrderKeysInTheAllowedSetAreIgnored() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone,
                                             pairedPublicKeys: [Data(repeating: 0, count: 32), mac.publicKey])
        guard case .reply = try gateway.receive(try client.start()) else { return XCTFail("paired Mac refused") }
        XCTAssertEqual(gateway.replaceAllowedKeys([Data(repeating: 0, count: 32)]), .ended(mac.peerID))
    }

    func testUnpairingThePhoneEndsTheMacSession() throws {
        var (client, gateway) = try established()
        XCTAssertEqual(client.replaceAllowedKeys([phone.publicKey, otherMac.publicKey]), .unaffected)
        XCTAssertEqual(client.replaceAllowedKeys([]), .ended(phone.peerID))
        XCTAssertFalse(client.isEstablished)
        XCTAssertTrue(client.isRevoked)
        XCTAssertThrowsError(try client.seal(Data([1]))) { XCTAssertEqual($0 as? SecureControlError, .revoked) }
        XCTAssertThrowsError(try client.receive(try gateway.seal(Data([1])))) {
            XCTAssertEqual($0 as? SecureControlError, .revoked)
        }
        XCTAssertEqual(client.replaceAllowedKeys([phone.publicKey]), .ended(phone.peerID))
    }

    func testUnpairingThePhoneMidHandshakeStopsTheMac() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        guard case .reply(let reply) = try gateway.receive(try client.start()) else { return XCTFail("no reply") }
        XCTAssertEqual(client.replaceAllowedKeys([]), .ended(phone.peerID))
        XCTAssertThrowsError(try client.receive(reply)) { XCTAssertEqual($0 as? SecureControlError, .revoked) }
        XCTAssertFalse(client.isEstablished)

        var fresh = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        _ = fresh.replaceAllowedKeys([])
        XCTAssertThrowsError(try fresh.start()) { XCTAssertEqual($0 as? SecureControlError, .revoked) }
    }

    func testPeerIDIsStableAndKeyDerived() {
        XCTAssertEqual(DeviceIdentity.peerID(for: mac.publicKey), mac.peerID)
        XCTAssertNotEqual(mac.peerID, otherMac.peerID)
        XCTAssertEqual(mac.peerID.raw.count, 32)
    }
}
