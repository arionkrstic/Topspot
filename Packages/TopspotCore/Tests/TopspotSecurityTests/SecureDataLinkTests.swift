import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

final class SecureDataLinkTests: XCTestCase {
    private let mac = DeviceIdentity()
    private let phone = DeviceIdentity()
    private let session = Data(repeating: 0xAB, count: 32)

    private func bind(clientSession: Data? = nil, clientTransport: TransportKind = .peerWiFi,
                      armed: TransportKind = .peerWiFi, client: DeviceIdentity? = nil) throws -> (NoiseTransport, NoiseTransport) {
        var initiator = try SecureDataInitiator(identity: client ?? mac, peerPublicKey: phone.publicKey,
                                                sessionHash: clientSession ?? session, transport: clientTransport)
        var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey,
                                                sessionHash: session, armed: armed)
        let (reply, gatewayLink) = try responder.accept(try initiator.start())
        let clientLink = try initiator.finish(reply)
        return (clientLink, gatewayLink)
    }

    func testDataLinkBindsToSessionAndTransport() throws {
        let (client, gateway) = try bind()
        XCTAssertEqual(client.handshakeHash, gateway.handshakeHash)
    }

    func testLinkFromAnotherSessionIsRejected() {
        XCTAssertThrowsError(try bind(clientSession: Data(repeating: 0xCD, count: 32)))
    }

    func testLinkForAnUnagreedTransportIsRejected() {
        // A cable presented while peer Wi-Fi was armed cannot attach.
        XCTAssertThrowsError(try bind(clientTransport: .usb, armed: .peerWiFi))
    }

    func testLinkFromAnotherDeviceIsRejected() {
        XCTAssertThrowsError(try bind(client: DeviceIdentity()))
    }

    func testRecordsRoundTripAcrossArbitraryStreamSplits() throws {
        let (clientLink, gatewayLink) = try bind()
        var sender = SealedRecordCodec(link: clientLink)
        var receiver = SealedRecordCodec(link: gatewayLink)
        let messages = [Data("GET / HTTP/1.1\r\n".utf8), Data(repeating: 7, count: 70_000), Data()]
        var stream = Data()
        for message in messages { stream.append(try sender.encode(message)) }

        var received = Data()
        var offset = stream.startIndex
        var step = 1
        while offset < stream.endIndex {
            let end = stream.index(offset, offsetBy: min(step, stream.endIndex - offset))
            for record in try receiver.decode(Data(stream[offset..<end])) { received.append(record) }
            offset = end
            step = step * 3 % 4093 + 1
        }
        XCTAssertEqual(received, messages.reduce(Data(), +))
        XCTAssertEqual(receiver.bufferedBytes, 0)
    }

    func testCorruptRecordFailsClosed() throws {
        let (clientLink, gatewayLink) = try bind()
        var sender = SealedRecordCodec(link: clientLink)
        var receiver = SealedRecordCodec(link: gatewayLink)
        var record = try sender.encode(Data("secret".utf8))
        record[record.index(before: record.endIndex)] ^= 1
        XCTAssertThrowsError(try receiver.decode(record))
        XCTAssertThrowsError(try receiver.decode(Data([0, 3, 1, 2, 3])), "length below the tag size")
    }

    func testDecoderBufferIsBounded() throws {
        let (_, gatewayLink) = try bind()
        var receiver = SealedRecordCodec(link: gatewayLink, maximumBuffered: 100)
        XCTAssertThrowsError(try receiver.decode(Data([0xFF, 0xFF]) + Data(repeating: 0, count: 99)))
    }
}
