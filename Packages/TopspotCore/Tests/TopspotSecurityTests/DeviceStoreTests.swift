import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

final class DeviceStoreTests: XCTestCase {
    func testIdentityIsCreatedOnceAndReloaded() throws {
        let store = InMemoryDeviceStore()
        XCTAssertNil(try store.loadIdentity())
        let first = try store.identity()
        let second = try store.identity()
        XCTAssertEqual(first.publicKey, second.publicKey)
    }

    func testPairingAndRevocation() throws {
        let store = InMemoryDeviceStore()
        let phone = DeviceIdentity(), other = DeviceIdentity()
        try store.addPaired(publicKey: phone.publicKey)
        try store.addPaired(publicKey: phone.publicKey)
        try store.addPaired(publicKey: other.publicKey)
        XCTAssertEqual(try store.pairedKeys().count, 2)
        XCTAssertEqual(try store.pairedPeers(), [phone.peerID, other.peerID])
        XCTAssertEqual(try store.publicKey(for: phone.peerID), phone.publicKey)
        try store.revoke(phone.peerID)
        XCTAssertEqual(try store.pairedPeers(), [other.peerID])
        XCTAssertNil(try store.publicKey(for: phone.peerID))
    }

    func testRevokedClientCanNoLongerOpenControl() throws {
        let store = InMemoryDeviceStore()
        let gatewayIdentity = try store.identity()
        let mac = DeviceIdentity()
        try store.addPaired(publicKey: mac.publicKey)
        try store.revoke(mac.peerID)
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: gatewayIdentity.publicKey)
        var gateway = SecureControlResponder(identity: gatewayIdentity, pairedPublicKeys: try store.pairedKeys())
        XCTAssertThrowsError(try gateway.receive(try client.start()))
    }

    func testSmallOrderAndMalformedKeysAreNeverStored() throws {
        let store = InMemoryDeviceStore()
        let smallOrder = [Data(repeating: 0, count: 32), Data([1]) + Data(repeating: 0, count: 31),
                          Data([0xec]) + Data(repeating: 0xff, count: 30) + Data([0xff])]
        for key in smallOrder + [Data(repeating: 9, count: 31)] {
            XCTAssertThrowsError(try store.addPaired(publicKey: key)) {
                XCTAssertEqual($0 as? DeviceStoreError, .invalidPublicKey)
            }
        }
        XCTAssertEqual(try store.pairedKeys(), [])
    }

    func testRevocationEndsTheLiveSessionThroughTheStore() throws {
        let store = InMemoryDeviceStore()
        let phone = try store.identity()
        let mac = DeviceIdentity(), otherMac = DeviceIdentity()
        try store.addPaired(publicKey: mac.publicKey)
        try store.addPaired(publicKey: otherMac.publicKey)
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: try store.pairedKeys())
        guard case .reply(let reply) = try gateway.receive(try client.start()) else { return XCTFail("no reply") }
        XCTAssertNil(try client.receive(reply))

        try store.revoke(otherMac.peerID)
        XCTAssertEqual(gateway.replaceAllowedKeys(try store.pairedKeys()), .unaffected)
        XCTAssertEqual(try gateway.receive(try client.seal(Data([1]))), .control(Data([1])))

        try store.revoke(mac.peerID)
        XCTAssertEqual(gateway.replaceAllowedKeys(try store.pairedKeys()), .ended(mac.peerID))
        XCTAssertThrowsError(try gateway.receive(try client.seal(Data([2])))) {
            XCTAssertEqual($0 as? SecureControlError, .revoked)
        }
    }

    func testANewIdentityStartsWithAnOpenLedger() throws {
        let store = InMemoryDeviceStore()
        _ = try store.identity()
        XCTAssertNotNil(try store.loadPairingLedger())
        XCTAssertFalse(store.pairingLedger(now: 1_000).isLocked(now: 1_000))
    }
}
