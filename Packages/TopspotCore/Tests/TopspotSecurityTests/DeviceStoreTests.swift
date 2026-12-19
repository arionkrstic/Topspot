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
}
