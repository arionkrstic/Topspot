import Crypto
import Foundation
import TopspotCore
import XCTest
@testable import TopspotSecurity

/// Known answers and invariants for the sealed data path (P2.1 second pass, docs/EFFICIENCY.md
/// "Data path"). The allocation changes there must leave every byte on the wire as it was; these
/// tests pin those bytes for fixed keys and counters: the length prefix, ciphertext then tag, the
/// nonce layout, counter progression over many records, the control envelope and a whole stream
/// link transcript.
///
/// Every expected value was computed by an independent Python reference of
/// Noise_KK_25519_ChaChaPoly_SHA256 built on pyca `cryptography` 50.0.1 (X25519, ChaCha20-Poly1305,
/// HMAC-SHA256), which first reproduced every vector in
/// `NoiseTests.testMatchesIndependentImplementationVectors`. Large outputs are pinned by SHA-256.
final class DataPathAllocationTests: XCTestCase {
    /// Both ends of a transport from a fixed KK handshake with empty payloads.
    private func fixedTransports(prologue: Data = Data("topspot-v1".utf8),
                                 client: UInt8 = 1, gateway: UInt8 = 2,
                                 clientEphemeral: UInt8 = 3, gatewayEphemeral: UInt8 = 4)
        throws -> (client: NoiseTransport, gateway: NoiseTransport) {
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: dataPathKey(client),
                                             remoteStatic: dataPathKey(gateway).publicKey.rawRepresentation,
                                             prologue: prologue, ephemeral: dataPathKey(clientEphemeral))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: dataPathKey(gateway),
                                             remoteStatic: dataPathKey(client).publicKey.rawRepresentation,
                                             prologue: prologue, ephemeral: dataPathKey(gatewayEphemeral))
        _ = try responder.readFirst(try initiator.writeFirst())
        let (reply, gatewayEnd) = try responder.writeSecond()
        let (_, clientEnd) = try initiator.readSecond(reply)
        return (clientEnd, gatewayEnd)
    }

    /// Records from `SealedRecordCodec`: `[length:2][ciphertext][tag]`, counters 0, 1, 2 on one
    /// end and 0 on the other. The `pong` record equals `NoiseTests`' vector: the handshake
    /// payloads change the hash, not the transport keys.
    func testRecordsMatchReferenceBytes() throws {
        let (client, gateway) = try fixedTransports()
        var sender = SealedRecordCodec(link: client)
        var receiver = SealedRecordCodec(link: gateway)

        let empty = try sender.encode(Data())
        XCTAssertEqual(empty, dataPathHex("0010376629cec31bfc39a0f9b8eb634ff106"))
        let alpha = try sender.encode(Data("alpha".utf8))
        XCTAssertEqual(alpha, dataPathHex("0015c780e54b3cc98053db69b1cb25e493779831cf5d9b"))
        let block = try sender.encode(Data(repeating: 0x42, count: 300))
        XCTAssertEqual(block.count, 318)
        XCTAssertEqual(block.prefix(24), dataPathHex("013c9a073c6f310805f17ea11d769ef0a624c4d27cfd8aa9"))
        XCTAssertEqual(dataPathDigest(block), "9caf03fb26dd50ff84de2f9b37638280f5ad01e2ec46022c97643f29865bc8ab")
        XCTAssertEqual(try receiver.decode(empty + alpha + block),
                       [Data(), Data("alpha".utf8), Data(repeating: 0x42, count: 300)])

        var answer = SealedRecordCodec(link: gateway)
        let pong = try answer.encode(Data("pong".utf8))
        XCTAssertEqual(pong, dataPathHex("00146e4e30e27d255120700206e5382433346cd02fe7"))
        var clientReader = SealedRecordCodec(link: client)
        XCTAssertEqual(try clientReader.decode(pong), [Data("pong".utf8)])

        // The bare transport seals the same bytes as the codec, without the prefix.
        var bare = client
        XCTAssertEqual(try bare.seal(Data()), empty.dropFirst(2))
        XCTAssertEqual(try bare.seal(Data("alpha".utf8)), alpha.dropFirst(2))
    }

    /// `encode(_:appendingTo:)` appends after what the buffer holds and starts the record there.
    func testAppendingEncodeKeepsEarlierBytes() throws {
        let (client, _) = try fixedTransports()
        var codec = SealedRecordCodec(link: client)
        var output = Data("kept".utf8)
        try codec.encode(Data(), appendingTo: &output)
        try codec.encode(Data("alpha".utf8), appendingTo: &output)
        XCTAssertEqual(output, Data("kept".utf8) + dataPathHex("0010376629cec31bfc39a0f9b8eb634ff106")
                       + dataPathHex("0015c780e54b3cc98053db69b1cb25e493779831cf5d9b"))
    }

    /// One send larger than a record: a full 65535-byte record (prefix ffff) and a 1016-byte one.
    func testMultiRecordSendMatchesReference() throws {
        let (client, gateway) = try fixedTransports()
        var sender = SealedRecordCodec(link: client)
        var receiver = SealedRecordCodec(link: gateway)
        let maximum = SealedRecordCodec.maximumPlaintext
        let big = Data((0..<(maximum + 1000)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })

        let wire = try sender.encode(big)
        XCTAssertEqual(wire.count, 66_555)
        XCTAssertEqual(wire.prefix(2), Data([0xff, 0xff]))
        let second = wire.startIndex + 2 + 65_535
        XCTAssertEqual(wire[second..<(second + 2)], Data([0x03, 0xf8]))
        XCTAssertEqual(dataPathDigest(wire), "58e6903d95d3036ac1938464ca669b18c963e986570d84704736a9b4bce6f7ab")

        var records: [Data] = []
        var offset = wire.startIndex
        while offset < wire.endIndex {
            let end = min(offset + 1448, wire.endIndex)
            records += try receiver.decode(wire[offset..<end])
            offset = end
        }
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first, big.prefix(maximum))
        XCTAssertEqual(records.last, big.suffix(1000))
        XCTAssertEqual(receiver.bufferedBytes, 0)
    }

    /// 512 records of 0 to 96 bytes: every record's counter is its position, so the digest of the
    /// whole stream changes if any nonce, prefix or tag placement does.
    func testCounterProgressionOverManyRecords() throws {
        let (client, gateway) = try fixedTransports()
        var sender = SealedRecordCodec(link: client)
        var receiver = SealedRecordCodec(link: gateway)
        var stream = Data()
        var plaintexts: [Data] = []
        for index in 0..<512 {
            let plaintext = Data((0..<(index % 97)).map { UInt8(truncatingIfNeeded: index &+ $0 &* 13) })
            plaintexts.append(plaintext)
            stream.append(try sender.encode(plaintext))
        }
        XCTAssertEqual(stream.count, 32_847)
        XCTAssertEqual(dataPathDigest(stream), "2b3f50e707810b34b7e56a0c611f9c16539a86c62a1e856959df257ea4b2425e")

        // Opened in reads that cut records anywhere, including inside the length prefix.
        var opened: [Data] = []
        var offset = stream.startIndex
        while offset < stream.endIndex {
            let end = min(offset + 1001, stream.endIndex)
            opened += try receiver.decode(stream[offset..<end])
            offset = end
        }
        XCTAssertEqual(opened, plaintexts)
    }

    /// A stream data link end to end with fixed identities and ephemerals: framed KK message 1 and
    /// 2, the key confirmation as record 0, then one record each way.
    func testStreamSessionTranscriptMatchesReference() throws {
        let mac = DeviceIdentity(privateKey: dataPathKey(0x11))
        let phone = DeviceIdentity(privateKey: dataPathKey(0x22))
        let session = Data(repeating: 0x5a, count: 32)
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session,
                                             transport: .usb, ephemeral: dataPathKey(0x44))
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session,
                                              armed: .usb, ephemeral: dataPathKey(0x55))

        let first = client.takeOutput()
        XCTAssertEqual(first, dataPathHex("0030ff2ee45601ec1b67310c7790404585ae697331eee1c1f8cf2419731c1fff3e6b8fb35f6a"
                                          + "0639a0f0130daa3ba0749377"))
        XCTAssertEqual(try gateway.receive(first), [])
        let reply = gateway.takeOutput()
        XCTAssertEqual(reply, dataPathHex("003038ab664bd86f77d7e66bdd9ae0792913a94fd8b33a1260027e4b46c1f4884c67b92ab224"
                                          + "f0fc1fc83570c2f5f76cd4f4"))
        XCTAssertEqual(try client.receive(reply), [])
        XCTAssertTrue(client.isEstablished)

        try client.send(Data("hello gateway".utf8))
        let confirmationAndRecord = client.takeOutput()
        XCTAssertEqual(confirmationAndRecord,
                       dataPathHex("0030c7ecdf82ae1de5f923ed8f33345c4add931a215feb843c5082c1801d5f40737b760f816dfb3e"
                                   + "5e2006af8082e739bb4e")
                       + dataPathHex("001d5e5223a133746374624e2c04b552dc6e3f9bf034a18d7fe9a8dca39124"))
        XCTAssertEqual(try gateway.receive(confirmationAndRecord), [Data("hello gateway".utf8)])
        XCTAssertTrue(gateway.isEstablished)

        try gateway.send(Data("hello client".utf8))
        let back = gateway.takeOutput()
        XCTAssertEqual(back, dataPathHex("001cb37ad1e127ec81c5040f98dfa15aba17bcf4e80e9dd2a165e2321dd9"))
        XCTAssertEqual(try client.receive(back), [Data("hello client".utf8)])
    }

    /// The control envelope `[3][ciphertext][tag]`, built in one allocation, keeps its bytes; an
    /// oversized message is refused before sealing and spends no counter.
    func testControlEnvelopeMatchesReference() throws {
        let mac = DeviceIdentity(privateKey: dataPathKey(0x21))
        let phoneKey = dataPathKey(0x22)
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phoneKey.publicKey.rawRepresentation,
                                                ephemeral: dataPathKey(0x23))
        let start = try client.start()
        XCTAssertEqual(start, dataPathHex("019a4503a98ab10fe8d354c9c42cbd0c9d7944f52e7d14d8ea59775e7dc9e3bf4b55cc2326"
                                          + "01f3ef852ba22fa15a0255df"))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: phoneKey, remoteStatic: mac.publicKey,
                                             prologue: topspotPrologue, ephemeral: dataPathKey(0x24))
        _ = try responder.readFirst(start.dropFirst())
        let (second, gatewayEnd) = try responder.writeSecond()
        let reply = Data([2]) + second
        XCTAssertEqual(reply, dataPathHex("0204bcd2e0d00f2cce5fe8f1c6c2fbec5c07fa56e3aa5c88a5689975d88b3fce05f212a40b"
                                          + "b182e94d831359c888cb32bd"))
        XCTAssertNil(try client.receive(reply))

        XCTAssertThrowsError(try client.seal(Data(count: SealedRecordCodec.maximumPlaintext + 1))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        let grant = try client.seal(Data("grant".utf8))
        XCTAssertEqual(grant, dataPathHex("038ca05cfd7d661c1cd7c63a7d4d486904b261ab83be"))
        XCTAssertEqual(grant.startIndex, 0)
        let grant2 = try client.seal(Data("grant2".utf8))
        XCTAssertEqual(grant2, dataPathHex("03adcc2c15cfc4fa5daaa7474cfa8964fabdbd84d804a4"))

        var gateway = gatewayEnd
        XCTAssertEqual(try gateway.open(grant.dropFirst()), Data("grant".utf8))
        XCTAssertEqual(try gateway.open(grant2.dropFirst()), Data("grant2".utf8))

        // The largest control message that fits still seals, at counter 2, into one envelope.
        let largest = try client.seal(Data(count: SealedRecordCodec.maximumPlaintext))
        XCTAssertEqual(largest.count, 1 + NoiseKK.maximumMessageLength)
        XCTAssertEqual(try gateway.open(largest.dropFirst()), Data(count: SealedRecordCodec.maximumPlaintext))
    }

    /// Control messages both ways with a random responder ephemeral: a tampered envelope fails
    /// and does not move the counter, so the genuine one still opens.
    func testControlRoundTripsAndRejectsTampering() throws {
        let mac = DeviceIdentity(privateKey: dataPathKey(0x31))
        let phone = DeviceIdentity(privateKey: dataPathKey(0x32))
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        guard case .reply(let reply) = try gateway.receive(try client.start()) else {
            return XCTFail("no handshake reply")
        }
        XCTAssertNil(try client.receive(reply))

        for index in 0..<40 {
            let message = Data((0..<(index * 7)).map { UInt8(truncatingIfNeeded: $0 &+ index) })
            let sealed = try client.seal(message)
            XCTAssertEqual(sealed.count, 1 + message.count + 16)
            XCTAssertEqual(sealed.first, 3)
            var tampered = sealed
            tampered[tampered.index(before: tampered.endIndex)] ^= 0x01
            XCTAssertThrowsError(try gateway.receive(tampered)) {
                XCTAssertEqual($0 as? SecureControlError, .decryptFailed)
            }
            XCTAssertEqual(try gateway.receive(sealed), .control(message))
            XCTAssertEqual(try client.receive(try gateway.seal(message)), message)
        }
    }

    /// A record altered anywhere, or cut short, fails to open and leaves the receive counter where
    /// it was; once opened, the same record never opens again.
    func testTamperedRecordsFailWithoutAdvancingTheCounter() throws {
        let (client, gateway) = try fixedTransports()
        var sender = client
        var receiver = gateway
        var last = Data()
        for index in 0..<64 {
            let plaintext = Data((0..<index).map { UInt8(truncatingIfNeeded: $0 &+ index) })
            let sealed = try sender.seal(plaintext)
            XCTAssertEqual(sealed.count, plaintext.count + 16)
            for position in Set([0, sealed.count / 2, sealed.count - 1]) {
                var tampered = sealed
                tampered[tampered.startIndex + position] ^= 0x80
                XCTAssertThrowsError(try receiver.open(tampered)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
            }
            XCTAssertThrowsError(try receiver.open(sealed.dropLast())) {
                XCTAssertEqual($0 as? NoiseError, .decryptFailed)
            }
            XCTAssertEqual(try receiver.open(sealed), plaintext)
            last = sealed
        }
        XCTAssertThrowsError(try receiver.open(last)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
    }

    /// The codec fails for good on a bad record, and refuses a declared length below the tag.
    func testCodecFailsClosedOnABadRecord() throws {
        let (client, gateway) = try fixedTransports()
        var sender = SealedRecordCodec(link: client)
        var receiver = SealedRecordCodec(link: gateway)
        let first = try sender.encode(Data("first".utf8))
        var second = try sender.encode(Data("second".utf8))
        second[second.startIndex + 5] ^= 0x01
        XCTAssertThrowsError(try receiver.decode(first + second)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertThrowsError(try receiver.decode(first)) { XCTAssertEqual($0 as? NoiseError, .wrongState) }

        var short = SealedRecordCodec(link: gateway)
        XCTAssertThrowsError(try short.decode(Data([0x00, 0x0f]) + Data(count: 15))) {
            XCTAssertEqual($0 as? NoiseError, .invalidMessage)
        }
    }

    /// The 12-byte nonce is four zero bytes and the little-endian counter, at every boundary.
    func testNonceLayoutAtCounterBoundaries() throws {
        let values: [UInt64] = [0, 1, 0xff, 0x100, 0xffff_ffff, 0x1_0000_0000, 0x0807_0605_0403_0201,
                                UInt64.max - 1, UInt64.max]
        for value in values {
            var expected = Data(count: 4)
            withUnsafeBytes(of: value.littleEndian) { expected.append(contentsOf: $0) }
            XCTAssertEqual(try CipherState.nonce(value).withUnsafeBytes { Data($0) }, expected, "counter \(value)")
        }
    }

    /// Fixed key 00..1f: counters 0 and 1 from a new cipher, and the last usable counter,
    /// 2^64 - 2. Noise reserves 2^64 - 1, so the next seal or open throws `nonceExhausted`
    /// without appending anything, and a failed open does not move the counter.
    func testCounterValuesAndExhaustionBound() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        var fresh = CipherState(key: key)
        XCTAssertEqual(try fresh.encrypt(associated: Data(), plaintext: Data("first".utf8)),
                       dataPathHex("7ed13042d9a817d4a9b9ffada55b61682a8d3073bf"))
        XCTAssertEqual(try fresh.encrypt(associated: Data(), plaintext: Data("second".utf8)),
                       dataPathHex("ec329030db4e17a8e667007638a7e47472c498ef4748"))
        XCTAssertEqual(fresh.nonce, 2)

        var sender = CipherState(key: key, testingNonce: UInt64.max - 1)
        var output = Data([0xaa])
        try sender.encrypt(associated: Data(), plaintext: Data("last".utf8), appendingTo: &output)
        let expected = Data([0xaa]) + dataPathHex("3c764971a7cb8e6f7742cea9bd6a627605b75a0f")
        XCTAssertEqual(output, expected)
        XCTAssertEqual(sender.nonce, UInt64.max)
        XCTAssertThrowsError(try sender.encrypt(associated: Data(), plaintext: Data("over".utf8), appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
        XCTAssertEqual(output, expected)
        XCTAssertEqual(sender.nonce, UInt64.max)

        let record = Data(output.dropFirst())
        var tampered = record
        tampered[tampered.startIndex] ^= 0x01
        var receiver = CipherState(key: key, testingNonce: UInt64.max - 1)
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), ciphertext: tampered)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(receiver.nonce, UInt64.max - 1)
        XCTAssertEqual(try receiver.decrypt(associated: Data(), ciphertext: record), Data("last".utf8))
        XCTAssertEqual(receiver.nonce, UInt64.max)
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), ciphertext: record)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
    }

    /// The codec at the exhaustion bound: a one-record send at 2^64 - 2 matches the reference with
    /// its prefix; a two-record send that runs out after its first record leaves the caller's
    /// buffer exactly as it was.
    func testCodecAtExhaustionBoundRollsBackOutput() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        func link() -> NoiseTransport {
            NoiseTransport(sender: CipherState(key: key, testingNonce: UInt64.max - 1), receiver: CipherState(key: key),
                           handshakeHash: Data(repeating: 0, count: 32))
        }
        var single = SealedRecordCodec(link: link())
        XCTAssertEqual(try single.encode(Data("last".utf8)), dataPathHex("00143c764971a7cb8e6f7742cea9bd6a627605b75a0f"))

        var double = SealedRecordCodec(link: link())
        var output = Data("kept".utf8)
        XCTAssertThrowsError(try double.encode(Data(count: SealedRecordCodec.maximumPlaintext + 1), appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
        XCTAssertEqual(output, Data("kept".utf8))
        XCTAssertThrowsError(try double.encode(Data("x".utf8), appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
        XCTAssertEqual(output, Data("kept".utf8))
    }
}

/// A fixed X25519 private key whose 32 raw bytes are all `byte`.
private func dataPathKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

private func dataPathHex(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func dataPathDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
