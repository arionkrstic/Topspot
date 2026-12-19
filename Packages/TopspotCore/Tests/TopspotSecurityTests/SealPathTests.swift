import Crypto
import Foundation
import TopspotCore
import XCTest
@testable import TopspotSecurity

/// The seal path (P2.1 sixth pass, docs/EFFICIENCY.md "Data path"): `CipherState.encrypt`, both
/// `NoiseTransport.seal` entry points, `SealedRecordCodec.encode`, `SecureStreamSession.send` and the
/// control envelope. Every byte must stay as `DataPathAllocationTests` pins it; these tests reuse
/// its known answers (computed there by an independent Python reference on pyca `cryptography`) and
/// also compare each seal with swift-crypto's own `SealedBox` built from an independently written
/// nonce, at counters across the 32-bit and 64-bit boundaries and sizes up to the largest record.
final class SealPathTests: XCTestCase {
    /// Fixed key 00..1f, as in `DataPathAllocationTests.testCounterValuesAndExhaustionBound`.
    private let sealPathFixedKey = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))

    /// `encrypt(associated:plaintext:appendingTo:)` appends ciphertext then tag, exactly as
    /// swift-crypto seals them, after whatever `output` held, and spends one counter per seal.
    func testCipherAppendsCiphertextThenTagAsSwiftCryptoSealsThem() throws {
        let counters: [UInt64] = [0, 1, 0xff, 0xffff_ffff, 0x1_0000_0000, 0x0807_0605_0403_0201, UInt64.max - 1]
        let sizes = [0, 1, 15, 16, 17, 63, 64, 1024, 16 * 1024, SealedRecordCodec.maximumPlaintext]
        for counter in counters {
            for size in sizes {
                let plaintext = sealPathPattern(size, seed: Int(truncatingIfNeeded: counter) &+ size)
                var cipher = CipherState(key: sealPathFixedKey, testingNonce: counter)
                var output = Data("kept".utf8)
                try cipher.encrypt(associated: Data(), plaintext: plaintext, appendingTo: &output)
                let expected = Data("kept".utf8) + (try sealPathReference(plaintext, key: sealPathFixedKey, counter: counter))
                XCTAssertEqual(output, expected, "counter \(counter), \(size) B")
                XCTAssertEqual(output.count, 4 + size + NoiseKK.tagLength)
                XCTAssertEqual(cipher.nonce, counter + 1)
            }
        }
    }

    /// The plaintext may be a slice that does not start at 0, and `output` a `Data` that does not
    /// start at 0 either: only the bytes in the slice are sealed, appended after the last byte held.
    func testCipherSealsSlicesIntoSlices() throws {
        let stream = sealPathPattern(3000, seed: 9)
        let slice = stream[700..<2100]
        var cipher = CipherState(key: sealPathFixedKey, testingNonce: 5)
        var output = Data("dropped|kept".utf8).dropFirst(8)
        XCTAssertEqual(output.startIndex, 8)
        try cipher.encrypt(associated: Data(), plaintext: slice, appendingTo: &output)
        XCTAssertEqual(Data(output), Data("kept".utf8) + (try sealPathReference(Data(slice), key: sealPathFixedKey, counter: 5)))
        XCTAssertEqual(cipher.nonce, 6)

        // The returning form gives its own storage starting at 0.
        var fresh = CipherState(key: sealPathFixedKey, testingNonce: 5)
        let sealed = try fresh.encrypt(associated: Data(), plaintext: slice)
        XCTAssertEqual(sealed.startIndex, 0)
        XCTAssertEqual(sealed, try sealPathReference(Data(slice), key: sealPathFixedKey, counter: 5))
    }

    /// The known answers of `DataPathAllocationTests` for the fixed key, through both forms.
    func testCipherKnownAnswers() throws {
        var fresh = CipherState(key: sealPathFixedKey)
        XCTAssertEqual(try fresh.encrypt(associated: Data(), plaintext: Data("first".utf8)),
                       sealPathHex("7ed13042d9a817d4a9b9ffada55b61682a8d3073bf"))
        var output = Data()
        try fresh.encrypt(associated: Data(), plaintext: Data("second".utf8), appendingTo: &output)
        XCTAssertEqual(output, sealPathHex("ec329030db4e17a8e667007638a7e47472c498ef4748"))
        XCTAssertEqual(fresh.nonce, 2)

        var last = CipherState(key: sealPathFixedKey, testingNonce: UInt64.max - 1)
        XCTAssertEqual(try last.encrypt(associated: Data(), plaintext: Data("last".utf8)),
                       sealPathHex("3c764971a7cb8e6f7742cea9bd6a627605b75a0f"))
    }

    /// Associated data is still authenticated (the handshake seals with the hash as associated data).
    func testCipherAuthenticatesAssociatedData() throws {
        let associated = Data(repeating: 0xa5, count: 32)
        let plaintext = Data("handshake payload".utf8)
        var cipher = CipherState(key: sealPathFixedKey, testingNonce: 3)
        let sealed = try cipher.encrypt(associated: associated, plaintext: plaintext)
        let nonce = try ChaChaPoly.Nonce(data: sealPathNonceBytes(3))
        let box = try ChaChaPoly.seal(plaintext, using: sealPathFixedKey, nonce: nonce, authenticating: associated)
        XCTAssertEqual(sealed, box.ciphertext + box.tag)

        var receiver = CipherState(key: sealPathFixedKey, testingNonce: 3)
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), ciphertext: sealed)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(try receiver.decrypt(associated: associated, ciphertext: sealed), plaintext)
    }

    /// Before a key exists (the first handshake payload) the plaintext passes through unchanged.
    func testCipherWithoutKeyPassesPlaintextThrough() throws {
        var cipher = CipherState()
        XCTAssertEqual(try cipher.encrypt(associated: Data(), plaintext: Data("clear".utf8)), Data("clear".utf8))
        var output = Data("a".utf8)
        try cipher.encrypt(associated: Data(), plaintext: Data("b".utf8), appendingTo: &output)
        XCTAssertEqual(output, Data("ab".utf8))
        XCTAssertEqual(cipher.nonce, 0)
    }

    /// Exhaustion: at 2^64 - 1 nothing is sealed, nothing appended and the counter stays.
    func testCipherExhaustionAppendsNothing() throws {
        var cipher = CipherState(key: sealPathFixedKey, testingNonce: UInt64.max)
        var output = Data("kept".utf8)
        for size in [0, 1, 1024] {
            XCTAssertThrowsError(try cipher.encrypt(associated: Data(), plaintext: Data(count: size), appendingTo: &output)) {
                XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
            }
            XCTAssertThrowsError(try cipher.encrypt(associated: Data(), plaintext: Data(count: size))) {
                XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
            }
        }
        XCTAssertEqual(output, Data("kept".utf8))
        XCTAssertEqual(cipher.nonce, UInt64.max)
    }

    /// Records, bare transport seals and appending seals from the fixed handshake all equal the
    /// `DataPathAllocationTests` known answers.
    func testTransportAndCodecKnownAnswers() throws {
        let (client, gateway) = try sealPathTransports()
        var codec = SealedRecordCodec(link: client)
        XCTAssertEqual(try codec.encode(Data()), sealPathHex("0010376629cec31bfc39a0f9b8eb634ff106"))
        XCTAssertEqual(try codec.encode(Data("alpha".utf8)), sealPathHex("0015c780e54b3cc98053db69b1cb25e493779831cf5d9b"))
        let block = try codec.encode(Data(repeating: 0x42, count: 300))
        XCTAssertEqual(block.count, 318)
        XCTAssertEqual(block.prefix(24), sealPathHex("013c9a073c6f310805f17ea11d769ef0a624c4d27cfd8aa9"))
        XCTAssertEqual(sealPathDigest(block), "9caf03fb26dd50ff84de2f9b37638280f5ad01e2ec46022c97643f29865bc8ab")

        var bare = client
        XCTAssertEqual(try bare.seal(Data()), sealPathHex("376629cec31bfc39a0f9b8eb634ff106"))
        var appended = Data("kept".utf8)
        try bare.seal(Data("alpha".utf8), appendingTo: &appended)
        XCTAssertEqual(appended, Data("kept".utf8) + sealPathHex("c780e54b3cc98053db69b1cb25e493779831cf5d9b"))

        var answer = gateway
        XCTAssertEqual(try answer.seal(Data("pong".utf8)), sealPathHex("6e4e30e27d255120700206e5382433346cd02fe7"))
    }

    /// A multi-record send is the per-record seals of its chunks, each behind its length, in order,
    /// sealed at consecutive counters; and the `DataPathAllocationTests` two-record digest holds.
    func testMultiRecordSendsAreConsecutiveRecordSeals() throws {
        let maximum = SealedRecordCodec.maximumPlaintext
        for size in [0, 1, maximum - 1, maximum, maximum + 1, 2 * maximum, 3 * maximum + 5] {
            let (client, gateway) = try sealPathTransports()
            var codec = SealedRecordCodec(link: client)
            var reference = client
            let plaintext = sealPathPattern(size, seed: size)
            var output = Data("kept".utf8)
            try codec.encode(plaintext, appendingTo: &output)

            var expected = Data("kept".utf8)
            var offset = plaintext.startIndex
            repeat {
                let end = min(offset + maximum, plaintext.endIndex)
                let sealed = try reference.seal(plaintext[offset..<end])
                expected.append(contentsOf: [UInt8(sealed.count >> 8), UInt8(sealed.count & 0xff)])
                expected.append(sealed)
                offset = end
            } while offset < plaintext.endIndex
            XCTAssertEqual(output, expected, "\(size) B")

            var receiver = SealedRecordCodec(link: gateway)
            XCTAssertEqual(Data(try receiver.decode(output.dropFirst(4)).joined()), plaintext, "\(size) B")
            // The next record from each is the same: the codec spent exactly as many counters.
            XCTAssertEqual(try codec.encode(Data("next".utf8)).dropFirst(2), try reference.seal(Data("next".utf8)))
        }

        let (client, _) = try sealPathTransports()
        var sender = SealedRecordCodec(link: client)
        let big = Data((0..<(maximum + 1000)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let wire = try sender.encode(big)
        XCTAssertEqual(wire.count, 66_555)
        XCTAssertEqual(sealPathDigest(wire), "58e6903d95d3036ac1938464ca669b18c963e986570d84704736a9b4bce6f7ab")
    }

    /// The stream session seals the same records: the `DataPathAllocationTests` transcript's record
    /// each way, and a two-record send framed as the codec frames it.
    func testStreamSessionSendsMatchReference() throws {
        let mac = DeviceIdentity(privateKey: sealPathKey(0x11))
        let phone = DeviceIdentity(privateKey: sealPathKey(0x22))
        let session = Data(repeating: 0x5a, count: 32)
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session,
                                             transport: .usb, ephemeral: sealPathKey(0x44))
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session,
                                              armed: .usb, ephemeral: sealPathKey(0x55))
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [])
        try client.send(Data("hello gateway".utf8))
        let first = client.takeOutput()
        XCTAssertEqual(first.suffix(31), sealPathHex("001d5e5223a133746374624e2c04b552dc6e3f9bf034a18d7fe9a8dca39124"))
        XCTAssertEqual(try gateway.receive(first), [Data("hello gateway".utf8)])
        try gateway.send(Data("hello client".utf8))
        XCTAssertEqual(gateway.takeOutput(), sealPathHex("001cb37ad1e127ec81c5040f98dfa15aba17bcf4e80e9dd2a165e2321dd9"))

        // A send of one byte more than a record: prefixes ffff and 0011, both records open in order.
        let maximum = SealedRecordCodec.maximumPlaintext
        let payload = sealPathPattern(maximum + 1, seed: 4)
        try client.send(payload)
        let wire = client.takeOutput()
        XCTAssertEqual(wire.count, 2 + 65_535 + 2 + 17)
        XCTAssertEqual(wire.prefix(2), Data([0xff, 0xff]))
        XCTAssertEqual(wire[(wire.startIndex + 65_537)..<(wire.startIndex + 65_539)], Data([0x00, 0x11]))
        XCTAssertEqual(try gateway.receive(wire), [payload.prefix(maximum), payload.suffix(1)])
        XCTAssertTrue(client.takeOutput().isEmpty)
    }

    /// Oversized: refused before sealing, nothing appended, no counter spent, on every entry point.
    func testOversizedSealsChangeNothing() throws {
        let (client, _) = try sealPathTransports()
        let tooLarge = Data(count: SealedRecordCodec.maximumPlaintext + 1)
        var transport = client
        XCTAssertThrowsError(try transport.seal(tooLarge)) { XCTAssertEqual($0 as? NoiseError, .messageTooLarge) }
        var output = Data("kept".utf8)
        XCTAssertThrowsError(try transport.seal(tooLarge, appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        XCTAssertEqual(output, Data("kept".utf8))
        XCTAssertEqual(try transport.seal(Data()), sealPathHex("376629cec31bfc39a0f9b8eb634ff106"))

        // The largest that fits seals into the 65535-byte Noise maximum.
        var largest = client
        XCTAssertEqual(try largest.seal(Data(count: SealedRecordCodec.maximumPlaintext)).count, NoiseKK.maximumMessageLength)
    }

    /// The codec at the exhaustion bound: the last record matches the known answer; a send that
    /// would need a counter past it leaves the caller's buffer as it was, mid-send included.
    func testExhaustionDuringASendLeavesOutputUnchanged() throws {
        func link() -> NoiseTransport {
            NoiseTransport(sender: CipherState(key: sealPathFixedKey, testingNonce: UInt64.max - 1),
                           receiver: CipherState(key: sealPathFixedKey), handshakeHash: Data(repeating: 0, count: 32))
        }
        var single = SealedRecordCodec(link: link())
        XCTAssertEqual(try single.encode(Data("last".utf8)), sealPathHex("00143c764971a7cb8e6f7742cea9bd6a627605b75a0f"))
        var output = Data("kept".utf8)
        XCTAssertThrowsError(try single.encode(Data("x".utf8), appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
        XCTAssertEqual(output, Data("kept".utf8))

        var double = SealedRecordCodec(link: link())
        XCTAssertThrowsError(try double.encode(Data(count: 2 * SealedRecordCodec.maximumPlaintext), appendingTo: &output)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }
        XCTAssertEqual(output, Data("kept".utf8))
    }

    /// Control envelopes keep the `DataPathAllocationTests` known answers and equal the kind byte
    /// followed by the bare transport seal; an oversized one spends no counter.
    func testControlEnvelopesMatchReference() throws {
        let mac = DeviceIdentity(privateKey: sealPathKey(0x21))
        let phoneKey = sealPathKey(0x22)
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phoneKey.publicKey.rawRepresentation,
                                                ephemeral: sealPathKey(0x23))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: phoneKey, remoteStatic: mac.publicKey,
                                             prologue: topspotPrologue, ephemeral: sealPathKey(0x24))
        _ = try responder.readFirst(try client.start().dropFirst())
        let (second, gatewayEnd) = try responder.writeSecond()
        XCTAssertNil(try client.receive(Data([2]) + second))

        XCTAssertThrowsError(try client.seal(Data(count: SealedRecordCodec.maximumPlaintext + 1))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        let grant = try client.seal(Data("grant".utf8))
        XCTAssertEqual(grant, sealPathHex("038ca05cfd7d661c1cd7c63a7d4d486904b261ab83be"))
        XCTAssertEqual(grant.startIndex, 0)
        XCTAssertEqual(try client.seal(Data("grant2".utf8)), sealPathHex("03adcc2c15cfc4fa5daaa7474cfa8964fabdbd84d804a4"))

        var gateway = gatewayEnd
        XCTAssertEqual(try gateway.open(grant.dropFirst()), Data("grant".utf8))

        // Every later envelope is the kind byte and what the gateway's peer end would seal next.
        // The gateway end's receive counter mirrors the client's send counter, so it opens each.
        _ = try gateway.open(sealPathHex("adcc2c15cfc4fa5daaa7474cfa8964fabdbd84d804a4"))
        for size in [0, 1, 16, 1024, SealedRecordCodec.maximumPlaintext] {
            let message = sealPathPattern(size, seed: size &+ 1)
            let envelope = try client.seal(message)
            XCTAssertEqual(envelope.first, 3)
            XCTAssertEqual(envelope.count, 1 + size + NoiseKK.tagLength)
            XCTAssertEqual(try gateway.open(envelope.dropFirst()), message, "\(size) B")
        }
    }
}

/// Swift-crypto's own seal at `counter`, ciphertext then tag, with the nonce written here.
private func sealPathReference(_ plaintext: Data, key: SymmetricKey, counter: UInt64) throws -> Data {
    let box = try ChaChaPoly.seal(plaintext, using: key, nonce: try ChaChaPoly.Nonce(data: sealPathNonceBytes(counter)),
                                  authenticating: Data())
    return box.ciphertext + box.tag
}

/// Noise's ChaChaPoly nonce: four zero bytes, then the counter little-endian.
private func sealPathNonceBytes(_ counter: UInt64) -> Data {
    var nonce = Data(count: 4)
    for shift in stride(from: 0, to: 64, by: 8) { nonce.append(UInt8(truncatingIfNeeded: counter >> UInt64(shift))) }
    return nonce
}

/// Both ends of a transport from the fixed KK handshake of `DataPathAllocationTests`.
private func sealPathTransports() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let prologue = Data("topspot-v1".utf8)
    var initiator = try NoiseKKHandshake(role: .initiator, localStatic: sealPathKey(1),
                                         remoteStatic: sealPathKey(2).publicKey.rawRepresentation,
                                         prologue: prologue, ephemeral: sealPathKey(3))
    var responder = try NoiseKKHandshake(role: .responder, localStatic: sealPathKey(2),
                                         remoteStatic: sealPathKey(1).publicKey.rawRepresentation,
                                         prologue: prologue, ephemeral: sealPathKey(4))
    _ = try responder.readFirst(try initiator.writeFirst())
    let (reply, gatewayEnd) = try responder.writeSecond()
    let (_, clientEnd) = try initiator.readSecond(reply)
    return (clientEnd, gatewayEnd)
}

/// A fixed X25519 private key whose 32 raw bytes are all `byte`.
private func sealPathKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

private func sealPathPattern(_ count: Int, seed: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &* 7 &+ 11) })
}

private func sealPathHex(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func sealPathDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
