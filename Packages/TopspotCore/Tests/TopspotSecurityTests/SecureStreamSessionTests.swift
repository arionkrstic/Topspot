import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

final class SecureStreamSessionTests: XCTestCase {
    private let mac = DeviceIdentity()
    private let phone = DeviceIdentity()
    private let session = Data(repeating: 0x5A, count: 32)

    /// Moves bytes between the two ends in uneven pieces until both are quiet.
    private func exchange(_ client: inout SecureStreamSession, _ gateway: inout SecureStreamSession,
                          chunk: Int = 7) throws -> (toClient: Data, toGateway: Data) {
        var atClient = Data(), atGateway = Data()
        var moved = true
        while moved {
            moved = false
            var out = client.takeOutput()
            while !out.isEmpty {
                moved = true
                let piece = out.prefix(chunk); out = Data(out.dropFirst(piece.count))
                for record in try gateway.receive(Data(piece)) { atGateway.append(record) }
            }
            out = gateway.takeOutput()
            while !out.isEmpty {
                moved = true
                let piece = out.prefix(chunk); out = Data(out.dropFirst(piece.count))
                for record in try client.receive(Data(piece)) { atClient.append(record) }
            }
        }
        return (atClient, atGateway)
    }

    func testHandshakeThenExactBytesBothWays() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session, transport: .peerWiFi)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: .peerWiFi)
        XCTAssertThrowsError(try client.send(Data("early".utf8)), "nothing is sent before the handshake")
        _ = try exchange(&client, &gateway)
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)

        let upload = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let download = Data("HTTP/1.1 200 OK\r\n\r\nhello".utf8)
        try client.send(upload)
        try gateway.send(download)
        let wire = client.takeOutput()
        XCTAssertNil(wire.range(of: upload.prefix(64)), "payload is not visible on the wire")
        var atGateway = Data()
        for record in try gateway.receive(wire) { atGateway.append(record) }
        let (atClient, more) = try exchange(&client, &gateway, chunk: 1_000)
        atGateway.append(more)
        XCTAssertEqual(atGateway, upload)
        XCTAssertEqual(atClient, download)
    }

    func testRecordsInTheHandshakeReadAreDelivered() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session, transport: .usb)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: .usb)
        _ = try gateway.receive(client.takeOutput())
        try gateway.send(Data("first".utf8))
        // Reply and first record arrive in one read.
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [Data("first".utf8)])
    }

    func testStaleSessionOrWrongTransportFails() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey,
                                             sessionHash: Data(repeating: 1, count: 32), transport: .peerWiFi)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: .peerWiFi)
        XCTAssertThrowsError(try gateway.receive(client.takeOutput()))
        XCTAssertThrowsError(try gateway.receive(Data([0])), "a failed session stays failed")

        var cable = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session, transport: .usb)
        var armedWiFi = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: .peerWiFi)
        XCTAssertThrowsError(try armedWiFi.receive(cable.takeOutput()))
    }

    func testOversizeHandshakeIsRefused() throws {
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: .peerWiFi)
        XCTAssertThrowsError(try gateway.receive(Data([0xFF, 0xFF, 0, 0])))
    }

    func testDiscoveryTagIsSessionSpecific() {
        let a = PeerDiscoveryTag.tag(sessionHash: session)
        XCTAssertEqual(a, PeerDiscoveryTag.tag(sessionHash: session))
        XCTAssertNotEqual(a, PeerDiscoveryTag.tag(sessionHash: Data(repeating: 1, count: 32)))
        XCTAssertEqual(a.count, 16)
    }
}
