import Crypto
import Foundation
import XCTest
import TopspotCore
@testable import TopspotSecurity

// S1 decoder fuzzing, second pass: the gaps `AdversarialTests` left in TopspotSecurity's
// parsers. Every input is also handed over as a slice that does not start at index 0; each
// handshake message, envelope and record is cut at every length; kind and length fields take
// their boundary values; small-order keys go into every key slot a peer controls; and the
// pairing ledger is decoded from damaged storage and then driven with extreme clock values.
// Every helper here is file-private and prefixed `SDF`/`sdf`. Fixed keys and seeds only.

/// Fixed-seed draws on `SplitMix64` (Support.swift).
private struct SDFSource {
    var random: SplitMix64

    init(seed: UInt64) { random = SplitMix64(seed: seed) }

    mutating func below(_ bound: Int) -> Int { random.below(bound) }

    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: random.next()) }

    mutating func bytes(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(max(0, count))
        for _ in 0..<max(0, count) { out.append(byte()) }
        return out
    }

    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }

    /// One to four structural mutations: bit flip, boundary byte, insertion, deletion,
    /// truncation, splice with another corpus entry.
    mutating func mutate(_ input: [UInt8], corpus: [[UInt8]]) -> [UInt8] {
        var bytes = input
        let rounds = 1 + below(4)
        for _ in 0..<rounds {
            switch below(6) {
            case 0:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let bit = UInt8(1) << UInt8(below(8))
                    bytes[at] ^= bit
                }
            case 1:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let boundary: [UInt8] = [0x00, 0x01, 0x2C, 0x30, 0x39, 0x7F, 0xFF]
                    let value = boundary[below(boundary.count)]
                    bytes[at] = value
                }
            case 2:
                let at = below(bytes.count + 1)
                let length = 1 + below(12)
                let extra = self.bytes(length)
                bytes.insert(contentsOf: extra, at: at)
            case 3:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(12))
                    bytes.removeSubrange(at..<(at + count))
                }
            case 4:
                let keep = below(bytes.count + 1)
                bytes = Array(bytes.prefix(keep))
            default:
                if !corpus.isEmpty {
                    let other = pick(corpus)
                    let cut = below(bytes.count + 1)
                    let from = below(other.count + 1)
                    bytes = Array(bytes[..<cut]) + Array(other[from...])
                }
            }
        }
        return bytes
    }

    mutating func mutateAny(_ corpus: [[UInt8]]) -> [UInt8] {
        let input = pick(corpus)
        return mutate(input, corpus: corpus)
    }
}

/// `bytes` as a `Data` slice starting at index 5, with other bytes on both sides of it in the
/// same storage, as an adapter may hand over part of a larger read.
private func sdfSlice(_ bytes: [UInt8]) -> Data {
    let padded = Data([0xEE, 0xEE, 0xEE, 0xEE, 0xEE]) + Data(bytes) + Data([0xDD, 0xDD])
    return padded[5..<(5 + bytes.count)]
}

/// A parser's result in comparable form: the value, or the error's description.
private enum SDFOutcome<Value: Equatable>: Equatable {
    case value(Value)
    case failure(String)
}

private func sdfOutcome<Value: Equatable>(_ body: () throws -> Value) -> SDFOutcome<Value> {
    do { return .value(try body()) } catch { return .failure(String(describing: error)) }
}

private func sdfFailure<Value: Equatable>(_ error: Error) -> SDFOutcome<Value> { .failure(String(describing: error)) }

/// Every small-order X25519 encoding Topspot refuses: the seven listed points and each with
/// the ignored top bit set.
private let sdfSmallOrderKeys: [[UInt8]] = X25519KeyCheck.smallOrderPoints.flatMap { point -> [[UInt8]] in
    var high = point
    high[31] |= 0x80
    return [point, high]
}

private func sdfHex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

final class SecurityDecoderFuzzTests: XCTestCase {
    private let mac = DeviceIdentity(privateKey: repeatedKey(0x11))
    private let phone = DeviceIdentity(privateKey: repeatedKey(0x22))
    private let otherMac = DeviceIdentity(privateKey: repeatedKey(0x33))
    private let sessionHash = Data(repeating: 0xA5, count: 32)

    // MARK: Pairing messages and offers

    func testPairingMessageEveryKindAndLengthWholeAndSliced() {
        XCTAssertThrowsError(try PairingMessage(decoding: Data())) { XCTAssertEqual($0 as? PairingError, .invalidMessage) }
        XCTAssertThrowsError(try PairingMessage(decoding: sdfSlice([]))) { XCTAssertEqual($0 as? PairingError, .invalidMessage) }
        for kind in 0...255 {
            for length in [0, 1, 31, 32, 33, 79, 80, 81, 200] {
                let input = [UInt8(kind)] + (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ kind) }
                let whole = sdfOutcome { try PairingMessage(decoding: Data(input)) }
                XCTAssertEqual(whole, sdfOutcome { try PairingMessage(decoding: sdfSlice(input)) }, "kind \(kind) length \(length)")
                let canonical: Bool
                switch (kind, length) {
                case (4, 32), (5, 80), (6, 80), (7, 32), (8, 0): canonical = true
                default: canonical = false
                }
                if canonical {
                    if case .value(let message) = whole {
                        XCTAssertEqual(message.encoded(), Data(input), "kind \(kind) length \(length)")
                    } else {
                        XCTFail("kind \(kind) length \(length): a canonical message was refused")
                    }
                } else {
                    XCTAssertEqual(whole, sdfFailure(PairingError.invalidMessage), "kind \(kind) length \(length)")
                }
                XCTAssertEqual(PairingMessage.isPairing(sdfSlice(input)), (4...8).contains(kind))
            }
        }
    }

    func testPairingOfferParserRefusesSmallOrderKeysAndWrongLengths() {
        let ephemeral = Array(repeatedKey(0x62).publicKey.rawRepresentation)
        let staticKey = Array(repeatedKey(0x22).publicKey.rawRepresentation)
        let nonce = [UInt8](repeating: 0x4E, count: TopspotPairing.nonceLength)
        func parse(_ offer: [UInt8], sliced: Bool) -> SDFOutcome<String> {
            sdfOutcome {
                let outcome = try PairingParsing.outcome(repeatedKey(0x61), remoteOffer: sliced ? sdfSlice(offer) : Data(offer),
                                                         transcript: Data("sdf".utf8), role: .initiator)
                return outcome.code + "/" + sdfHex(outcome.remoteStatic)
            }
        }
        let genuine = ephemeral + staticKey + nonce
        XCTAssertEqual(parse(genuine, sliced: true), parse(genuine, sliced: false))
        XCTAssertEqual(parse(genuine, sliced: true), parse(genuine, sliced: true), "deterministic")
        guard case .value(let text) = parse(genuine, sliced: true) else { return XCTFail("the genuine offer must parse") }
        XCTAssertTrue(text.hasSuffix("/" + sdfHex(Data(staticKey))))

        var refused: [[UInt8]] = []
        for key in sdfSmallOrderKeys {
            refused.append(key + staticKey + nonce)
            refused.append(ephemeral + key + nonce)
        }
        for length in [0, 1, 32, 64, 79, 81, 160] { refused.append(Array((genuine + genuine).prefix(length))) }
        for offer in refused {
            XCTAssertEqual(parse(offer, sliced: false), sdfFailure(PairingError.invalidMessage), "\(offer.count) bytes")
            XCTAssertEqual(parse(offer, sliced: true), sdfFailure(PairingError.invalidMessage), "\(offer.count) bytes, sliced")
        }

        var source = SDFSource(seed: 0x5DF_0FFE)
        for iteration in 0..<60 {
            let offer = source.bytes(TopspotPairing.offerLength)
            let whole = parse(offer, sliced: false)
            XCTAssertEqual(whole, parse(offer, sliced: true), "iteration \(iteration)")
            if case .failure(let reason) = whole {
                XCTAssertEqual(reason, String(describing: PairingError.invalidMessage), "iteration \(iteration)")
            }
        }
    }

    /// The public pairing steps with hostile peer messages: a commitment of any length, a
    /// reveal that matches its commitment but carries a small-order or truncated offer, and
    /// offers of the wrong length or with small-order keys.
    func testPairingStepsRefuseHostileMessages() throws {
        for length in 0...64 {
            var phoneSide = PairingResponder(localStatic: phone.privateKey, ephemeral: repeatedKey(0x62),
                                             nonce: Data(repeating: 2, count: 16))
            let commitment = sdfSlice([UInt8](repeating: 0xC0, count: length))
            let outcome = sdfOutcome { try phoneSide.respond(toCommitment: commitment) }
            if length == 32 {
                guard case .value(let offer) = outcome else { return XCTFail("a 32-byte commitment must be answered") }
                XCTAssertEqual(offer.count, TopspotPairing.offerLength)
            } else {
                XCTAssertEqual(outcome, sdfFailure(PairingError.invalidMessage), "commitment of \(length) bytes")
            }
        }

        let staticKey = Array(mac.publicKey)
        let nonce = [UInt8](repeating: 1, count: 16)
        var hostileReveals: [[UInt8]] = sdfSmallOrderKeys.map { $0 + staticKey + nonce }
        hostileReveals += sdfSmallOrderKeys.map { Array(repeatedKey(0x61).publicKey.rawRepresentation) + $0 + nonce }
        hostileReveals += [[], [6], Array(repeating: 0x42, count: 79), Array(repeating: 0x42, count: 81)]
        for reveal in hostileReveals {
            // The phone committed to exactly these bytes, so they reach the offer parser.
            var phoneSide = PairingResponder(localStatic: phone.privateKey, ephemeral: repeatedKey(0x62),
                                             nonce: Data(repeating: 2, count: 16))
            _ = try phoneSide.respond(toCommitment: TopspotPairing.commitment(Data(reveal)))
            XCTAssertEqual(sdfOutcome { try phoneSide.finish(reveal: sdfSlice(reveal)).code }, sdfFailure(PairingError.invalidMessage),
                           "reveal of \(reveal.count) bytes")
            // And a reveal that does not match the commitment is refused before parsing.
            var other = PairingResponder(localStatic: phone.privateKey, ephemeral: repeatedKey(0x62),
                                         nonce: Data(repeating: 2, count: 16))
            _ = try other.respond(toCommitment: Data(repeating: 0, count: 32))
            XCTAssertEqual(sdfOutcome { try other.finish(reveal: sdfSlice(reveal)).code }, sdfFailure(PairingError.commitmentMismatch))

            var macSide = PairingInitiator(localStatic: mac.privateKey, ephemeral: repeatedKey(0x61), nonce: Data(nonce))
            _ = try macSide.commit()
            XCTAssertEqual(sdfOutcome { try macSide.reveal(after: sdfSlice(reveal)).1.code }, sdfFailure(PairingError.invalidMessage),
                           "offer of \(reveal.count) bytes")
        }
    }

    /// The peer's confirmation tag is attacker-chosen bytes of any length, whether it arrives
    /// before or after the local user answers. Only the genuine tag, also as a slice, pairs.
    func testPairingConfirmationTagsOfAnyLength() throws {
        var macSide = PairingInitiator(localStatic: mac.privateKey, ephemeral: repeatedKey(0x61), nonce: Data(repeating: 1, count: 16))
        var phoneSide = PairingResponder(localStatic: phone.privateKey, ephemeral: repeatedKey(0x62), nonce: Data(repeating: 2, count: 16))
        let offer = try phoneSide.respond(toCommitment: try macSide.commit())
        let (reveal, macOutcome) = try macSide.reveal(after: offer)
        let phoneOutcome = try phoneSide.finish(reveal: reveal)
        XCTAssertEqual(macOutcome.code, phoneOutcome.code)
        let genuine = [UInt8](macOutcome.confirmation())
        let own = PairingConfirmation.Action.sendConfirmation(phoneOutcome.confirmation())
        let store = PairingConfirmation.Action.store(remoteStatic: mac.publicKey)

        var source = SDFSource(seed: 0x5DF_C0F1)
        var tags: [[UInt8]] = [0, 1, 16, 31, 32, 33, 64, 4096].map { source.bytes($0) }
        for position in [0, 15, 31] {
            var flipped = genuine
            flipped[position] ^= 0x01
            tags.append(flipped)
        }
        tags.append(Array(genuine.prefix(31)))
        tags.append(genuine + [0])
        for tag in tags {
            var afterUser = PairingConfirmation(outcome: phoneOutcome, now: 0)
            XCTAssertEqual(afterUser.userAnswered(codesMatch: true, now: 1), [own])
            XCTAssertEqual(afterUser.receivedPeerConfirmation(sdfSlice(tag), now: 2), [.abort], "\(tag.count) bytes")
            XCTAssertEqual(afterUser.state, .failed(.badPeerConfirmation))

            var beforeUser = PairingConfirmation(outcome: phoneOutcome, now: 0)
            XCTAssertEqual(beforeUser.receivedPeerConfirmation(sdfSlice(tag), now: 1), [])
            XCTAssertEqual(beforeUser.userAnswered(codesMatch: true, now: 2), [own, .abort], "\(tag.count) bytes, held")
            XCTAssertEqual(beforeUser.state, .failed(.badPeerConfirmation))

            var twice = PairingConfirmation(outcome: phoneOutcome, now: 0)
            XCTAssertEqual(twice.receivedPeerConfirmation(sdfSlice(genuine), now: 1), [])
            XCTAssertEqual(twice.receivedPeerConfirmation(sdfSlice(tag), now: 1), [.abort], "a second held tag")
        }
        var paired = PairingConfirmation(outcome: phoneOutcome, now: 0)
        XCTAssertEqual(paired.userAnswered(codesMatch: true, now: 1), [own])
        XCTAssertEqual(paired.receivedPeerConfirmation(sdfSlice(genuine), now: 2), [store])
        var heldGenuine = PairingConfirmation(outcome: phoneOutcome, now: 0)
        XCTAssertEqual(heldGenuine.receivedPeerConfirmation(sdfSlice(genuine), now: 1), [])
        XCTAssertEqual(heldGenuine.userAnswered(codesMatch: true, now: 2), [own, store])
    }

    // MARK: Noise handshake messages

    func testNoiseHandshakeMessagesAtEveryLengthAndBoundary() throws {
        let prologue = Data("sdf-noise".utf8)
        func initiator() throws -> NoiseKKHandshake {
            try NoiseKKHandshake(role: .initiator, localStatic: repeatedKey(1), remoteStatic: repeatedKey(2).publicKey.rawRepresentation,
                                 prologue: prologue, ephemeral: repeatedKey(3))
        }
        func responder() throws -> NoiseKKHandshake {
            try NoiseKKHandshake(role: .responder, localStatic: repeatedKey(2), remoteStatic: repeatedKey(1).publicKey.rawRepresentation,
                                 prologue: prologue, ephemeral: repeatedKey(4))
        }
        let hello = Data("hello".utf8), world = Data("world".utf8)
        var client = try initiator()
        let first = [UInt8](try client.writeFirst(payload: hello))
        var gateway = try responder()
        XCTAssertEqual(try gateway.readFirst(Data(first)), hello)
        let second = [UInt8](try gateway.writeSecond(payload: world).0)
        XCTAssertEqual(first.count, 32 + hello.count + 16)
        XCTAssertEqual(second.count, 32 + world.count + 16)

        func readFirst(_ input: [UInt8], sliced: Bool) throws -> SDFOutcome<Data> {
            var handshake = try responder()
            return sdfOutcome { try handshake.readFirst(sliced ? sdfSlice(input) : Data(input)) }
        }
        func readSecond(_ input: [UInt8], sliced: Bool) throws -> SDFOutcome<Data> {
            var handshake = try initiator()
            _ = try handshake.writeFirst(payload: hello)
            return sdfOutcome { try handshake.readSecond(sliced ? sdfSlice(input) : Data(input)).0 }
        }
        typealias Reader = ([UInt8], Bool) throws -> SDFOutcome<Data>
        let readers: [(String, [UInt8], Data, Reader)] = [("readFirst", first, hello, readFirst), ("readSecond", second, world, readSecond)]
        for (name, genuine, payload, read) in readers {
            for count in 0...(genuine.count + 2) {
                let input = count <= genuine.count ? Array(genuine.prefix(count)) : genuine + [UInt8](repeating: 0x33, count: count - genuine.count)
                let expected: SDFOutcome<Data>
                if count < 48 {
                    expected = sdfFailure(NoiseError.invalidMessage)
                } else if count == genuine.count {
                    expected = .value(payload)
                } else {
                    expected = sdfFailure(NoiseError.decryptFailed)
                }
                XCTAssertEqual(try read(input, true), expected, "\(name) at \(count) bytes, sliced")
                if count % 4 == 0 || count == genuine.count {
                    XCTAssertEqual(try read(input, false), expected, "\(name) at \(count) bytes")
                }
            }
            for key in sdfSmallOrderKeys {
                XCTAssertEqual(try read(key + genuine[32...], true), sdfFailure(NoiseError.invalidMessage), "\(name): small-order ephemeral")
            }
            let largest = Array(genuine.prefix(32)) + [UInt8](repeating: 0, count: NoiseKK.maximumMessageLength - 32)
            XCTAssertEqual(try read(largest, true), sdfFailure(NoiseError.decryptFailed), "\(name) at the length bound")
            XCTAssertEqual(try read(largest + [0], true), sdfFailure(NoiseError.invalidMessage), "\(name) past the length bound")
        }
    }

    // MARK: Secure control envelopes

    func testSecureControlEnvelopesAtEveryKindAndLength() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey, ephemeral: repeatedKey(0x44))
        let hello = [UInt8](try client.start())
        let pending = client
        func gateway() -> SecureControlResponder {
            SecureControlResponder(identity: phone, pairedPublicKeys: [otherMac.publicKey, mac.publicKey])
        }
        /// The responder's answer as text: the reply bytes differ per run (fresh ephemeral).
        func answer(_ input: Data) -> SDFOutcome<String> {
            var responder = gateway()
            return sdfOutcome {
                switch try responder.receive(input) {
                case .reply: return "reply"
                case .control(let bytes): return "control \(bytes.count)"
                }
            }
        }
        let unexpected: SDFOutcome<String> = sdfFailure(SecureControlError.unexpectedMessage)
        for kind in 0...255 {
            let input = [UInt8(kind)] + hello.dropFirst()
            XCTAssertEqual(answer(sdfSlice(input)), kind == 1 ? .value("reply") : unexpected, "kind \(kind)")
        }
        for count in 0...hello.count {
            let input = Array(hello.prefix(count))
            let expected: SDFOutcome<String> = count == 0 ? unexpected
                : count == hello.count ? .value("reply") : sdfFailure(SecureControlError.unknownPeer)
            XCTAssertEqual(answer(sdfSlice(input)), expected, "message 1 cut at \(count)")
            XCTAssertEqual(answer(Data(input)), expected, "message 1 cut at \(count)")
        }

        var established = gateway()
        guard case .reply(let replyData) = try established.receive(sdfSlice(hello)) else { return XCTFail("no reply") }
        let reply = [UInt8](replyData)
        // The Mac's side: each kind, and the reply cut at every length.
        for kind in 0...255 {
            var side = pending
            let outcome = sdfOutcome { try side.receive(sdfSlice([UInt8(kind)] + reply.dropFirst())) }
            let expected: SDFOutcome<Data?> = kind == 2 ? .value(nil) : sdfFailure(SecureControlError.unexpectedMessage)
            XCTAssertEqual(outcome, expected, "reply kind \(kind)")
            XCTAssertEqual(side.isEstablished, kind == 2)
        }
        for count in 0...(reply.count + 1) {
            var side = pending
            let input = count <= reply.count ? Array(reply.prefix(count)) : reply + [0]
            let expected: SDFOutcome<Data?> = count == 0 ? sdfFailure(SecureControlError.unexpectedMessage)
                : count == reply.count ? .value(nil) : sdfFailure(SecureControlError.handshakeFailed)
            XCTAssertEqual(sdfOutcome { try side.receive(sdfSlice(input)) }, expected, "reply cut at \(count)")
        }
        XCTAssertNil(try client.receive(sdfSlice(reply)))

        // Sealed control messages cut at every length, on copies of the established gateway.
        let body = Data("{\"goodbye\":{}}".utf8)
        let sealed = [UInt8](try client.seal(body))
        for count in 0...(sealed.count + 1) {
            var copy = established
            let input = count <= sealed.count ? Array(sealed.prefix(count)) : sealed + [0]
            let expected: SDFOutcome<SecureControlResponder.Output> = count == 0 ? sdfFailure(SecureControlError.unexpectedMessage)
                : count == sealed.count ? .value(.control(body)) : sdfFailure(SecureControlError.decryptFailed)
            XCTAssertEqual(sdfOutcome { try copy.receive(sdfSlice(input)) }, expected, "sealed cut at \(count)")
        }
        for kind in 0...255 where kind != 3 {
            var copy = established
            XCTAssertEqual(sdfOutcome { try copy.receive(sdfSlice([UInt8(kind)] + sealed.dropFirst())) },
                           sdfFailure(SecureControlError.unexpectedMessage), "kind \(kind) once established")
        }
    }

    // MARK: Sealed record codec

    func testSealedRecordCodecPrefixesSlicesAndLengthFields() throws {
        let (clientLink, gatewayLink) = try fixedKKTransports()
        var sender = SealedRecordCodec(link: clientLink)
        let plaintexts = [Data(), Data("a".utf8), Data(repeating: 7, count: 300)]
        var wire: [UInt8] = []
        var ends: [Int] = []
        for plaintext in plaintexts {
            wire += [UInt8](try sender.encode(plaintext))
            ends.append(wire.count)
        }
        XCTAssertEqual(ends, [18, 37, 355])
        for cut in 0...wire.count {
            var receiver = SealedRecordCodec(link: gatewayLink)
            let delivered = try receiver.decode(sdfSlice(Array(wire.prefix(cut))))
            let complete = ends.filter { $0 <= cut }.count
            XCTAssertEqual(delivered, Array(plaintexts.prefix(complete)), "cut at \(cut)")
            XCTAssertEqual(receiver.bufferedBytes, cut - (complete == 0 ? 0 : ends[complete - 1]), "cut at \(cut)")
        }
        var byteByByte = SealedRecordCodec(link: gatewayLink)
        var delivered: [Data] = []
        for byte in wire { delivered += try byteByByte.decode(sdfSlice([byte])) }
        XCTAssertEqual(delivered, plaintexts)
        XCTAssertEqual(byteByByte.bufferedBytes, 0)

        // The largest record (length field 0xFFFF) and one byte more, in sliced reads.
        var bigSender = SealedRecordCodec(link: clientLink)
        let largest = Data(repeating: 9, count: SealedRecordCodec.maximumPlaintext)
        let bigFirst = [UInt8](try bigSender.encode(largest))
        let bigRest = [UInt8](try bigSender.encode(Data(repeating: 8, count: SealedRecordCodec.maximumPlaintext + 1)))
        let big = bigFirst + bigRest
        XCTAssertEqual(Array(big.prefix(2)), [0xFF, 0xFF])
        var bigReceiver = SealedRecordCodec(link: gatewayLink)
        var source = SDFSource(seed: 0x5DF_5EA1)
        var offset = 0
        var bigDelivered: [Data] = []
        while offset < big.count {
            let step = 1 + source.below(4096)
            let end = min(big.count, offset + step)
            bigDelivered += try bigReceiver.decode(sdfSlice(Array(big[offset..<end])))
            XCTAssertLessThanOrEqual(bigReceiver.bufferedBytes, bigReceiver.maximumBuffered)
            offset = end
        }
        XCTAssertEqual(bigDelivered.map(\.count), [SealedRecordCodec.maximumPlaintext, SealedRecordCodec.maximumPlaintext, 1])

        // Length fields at their boundaries, each on a fresh receiver.
        let cases: [([[UInt8]], NoiseError)] = [
            ([[0x00, 0x00]], .invalidMessage),
            ([[0x00, 0x0F] + [UInt8](repeating: 0, count: 15)], .invalidMessage),
            ([[0x00], [0x0F]], .invalidMessage),
            ([[0x00, 0x10] + [UInt8](repeating: 0, count: 16)], .decryptFailed),
            ([[0xFF, 0xFF] + [UInt8](repeating: 0, count: 65_535)], .decryptFailed),
            ([[0xFF], [0xFF] + [UInt8](repeating: 0, count: 65_535)], .decryptFailed),
        ]
        for (reads, expectedError) in cases {
            var receiver = SealedRecordCodec(link: gatewayLink)
            var thrown: Error?
            for read in reads {
                do {
                    let records = try receiver.decode(sdfSlice(read))
                    XCTAssertEqual(records, [])
                } catch {
                    thrown = error
                    break
                }
            }
            XCTAssertEqual(thrown as? NoiseError, expectedError, "\(reads.map(\.count)) bytes")
            XCTAssertThrowsError(try receiver.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
            XCTAssertEqual(receiver.bufferedBytes, 0)
        }
        // A small bound: a declared 65535-byte record is held up to the bound, then refused.
        var bounded = SealedRecordCodec(link: gatewayLink, maximumBuffered: 64)
        XCTAssertEqual(try bounded.decode(sdfSlice([0xFF, 0xFF] + [UInt8](repeating: 0, count: 62))), [])
        XCTAssertEqual(bounded.bufferedBytes, 64)
        XCTAssertThrowsError(try bounded.decode(sdfSlice([0]))) { XCTAssertEqual($0 as? NoiseError, .messageTooLarge) }
        XCTAssertThrowsError(try bounded.decode(sdfSlice(wire))) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
    }

    // MARK: Stream data link handshake reader and key confirmation

    func testStreamSessionHandshakeReaderAtEveryCut() throws {
        func responder() throws -> SecureStreamSession {
            try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash, armed: .usb,
                                    ephemeral: repeatedKey(0x55))
        }
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                             transport: .usb, ephemeral: repeatedKey(0x44))
        let first = [UInt8](client.takeOutput())
        let pending = client
        var reference = try responder()
        XCTAssertEqual(try reference.receive(sdfSlice(first)), [])
        let reply = [UInt8](reference.takeOutput())
        let answered = reference
        XCTAssertEqual(try client.receive(sdfSlice(reply)), [])
        let confirmation = [UInt8](client.takeOutput())
        let payload = Data("resume".utf8)
        try client.send(payload)
        let record = [UInt8](client.takeOutput())
        let genuine = first + confirmation + record
        XCTAssertEqual(first.count, 50)
        XCTAssertEqual(confirmation.count, 50)

        for cut in 0...genuine.count {
            var gateway = try responder()
            let delivered = try gateway.receive(sdfSlice(Array(genuine.prefix(cut))))
            let answeredFirst = cut >= first.count
            let confirmed = cut >= first.count + confirmation.count
            XCTAssertEqual(delivered, cut == genuine.count ? [payload] : [], "cut at \(cut)")
            XCTAssertEqual(gateway.isEstablished, confirmed, "cut at \(cut)")
            XCTAssertEqual(gateway.isAwaitingConfirmation, answeredFirst && !confirmed, "cut at \(cut)")
            XCTAssertEqual(gateway.takeOutput().isEmpty, !answeredFirst, "cut at \(cut)")
            XCTAssertFalse(gateway.hasFailed)
        }

        // Hostile handshake frames: each read fails the session for good.
        let tooLarge = String(describing: NoiseError.messageTooLarge)
        let invalid = String(describing: NoiseError.invalidMessage)
        let largestFrame: [UInt8] = [0x04, 0x00] + Array(first[2..<34]) + [UInt8](repeating: 0, count: 1024 - 32)
        var hostile: [([[UInt8]], String)] = [
            ([[0x04, 0x01]], tooLarge),
            ([[0xFF, 0xFF]], tooLarge),
            ([[0x04], [0x01]], tooLarge),
            ([[0x00, 0x00]], invalid),
            ([largestFrame], String(describing: NoiseError.decryptFailed)),
        ]
        for key in sdfSmallOrderKeys {
            let frame: [UInt8] = [0x00, 0x30] + key + [UInt8](repeating: 0, count: 16)
            hostile.append(([frame], invalid))
        }
        for (reads, expected) in hostile {
            var gateway = try responder()
            var thrown: String?
            for read in reads {
                do {
                    let records = try gateway.receive(sdfSlice(read))
                    XCTAssertEqual(records, [])
                } catch {
                    thrown = String(describing: error)
                    break
                }
            }
            XCTAssertEqual(thrown, expected, "\(reads.map(\.count))")
            XCTAssertTrue(gateway.hasFailed)
            XCTAssertThrowsError(try gateway.receive(sdfSlice(first))) { XCTAssertEqual($0 as? DataLinkError, .wrongState) }
        }
        // The Mac's reader of message 2.
        let hostileReplies: [([UInt8], NoiseError)] = [
            ([0x04, 0x01], .messageTooLarge),
            ([0x00, 0x2F] + Array(reply[2..<49]), .invalidMessage),
            (Array(reply.prefix(reply.count - 1)) + [reply[reply.count - 1] ^ 0x01], .decryptFailed),
        ]
        for (input, error) in hostileReplies {
            var side = pending
            XCTAssertThrowsError(try side.receive(sdfSlice(input))) { XCTAssertEqual($0 as? NoiseError, error) }
            XCTAssertFalse(side.isEstablished)
            XCTAssertThrowsError(try side.send(Data([1])))
        }

        // The key confirmation with each byte flipped: a flipped length byte asks for more
        // bytes than arrived (still waiting, never ready); any other flip fails the session.
        for position in confirmation.indices {
            var flipped = confirmation
            flipped[position] ^= 0x01
            var gateway = answered
            let outcome = sdfOutcome { try gateway.receive(sdfSlice(flipped)) }
            if position < 2 {
                XCTAssertEqual(outcome, .value([]), "length byte \(position)")
                XCTAssertFalse(gateway.hasFailed)
            } else {
                XCTAssertEqual(outcome, sdfFailure(NoiseError.decryptFailed), "byte \(position)")
                XCTAssertTrue(gateway.hasFailed)
            }
            XCTAssertFalse(gateway.isEstablished, "byte \(position)")
        }
        var shortLength = answered
        XCTAssertThrowsError(try shortLength.receive(sdfSlice([0x00, 0x0F] + confirmation[2...]))) {
            XCTAssertEqual($0 as? NoiseError, .invalidMessage)
        }
        // An authentic first record that is not the confirmation is refused.
        var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: sessionHash,
                                                transport: .usb, ephemeral: repeatedKey(0x44))
        XCTAssertEqual([UInt8](framed(try initiator.start())), first)
        var codec = SealedRecordCodec(link: try initiator.finish(unframed(Data(reply))))
        let wrong = try codec.encode(Data("not the confirmation".utf8))
        var refused = answered
        XCTAssertThrowsError(try refused.receive(sdfSlice([UInt8](wrong)))) { XCTAssertEqual($0 as? DataLinkError, .confirmationFailed) }
        XCTAssertFalse(refused.isEstablished)
        var accepted = answered
        XCTAssertEqual(try accepted.receive(sdfSlice(confirmation + record)), [payload])
    }

    // MARK: Pairing ledger

    private func ledgerJSON(_ fields: String) -> [UInt8] { Array("{\(fields)}".utf8) }

    func testPairingLedgerDecoderRefusesEachFaultAndClampsLockouts() throws {
        let now: TimeInterval = 1000
        let failSafe = PairingLedger.failSafe(now: now)
        let locked = ledgerJSON(#""failures":[],"format":1,"lastSeen":1000,"lockedUntil":1100,"lockoutCount":1"#)
        let ledger = PairingLedger.decode(sdfSlice(locked), now: now)
        XCTAssertNotEqual(ledger, failSafe, "the hand-built layout is the real one")
        XCTAssertEqual(ledger.lockedUntil, 1100)
        XCTAssertEqual(ledger.remainingLockout(now: now), 100)

        let atBound = locked + [UInt8](repeating: UInt8(ascii: " "), count: PairingLedger.maximumEncodedSize - locked.count)
        XCTAssertEqual(PairingLedger.decode(sdfSlice(atBound), now: now), ledger, "white space up to the bound")
        XCTAssertEqual(PairingLedger.decode(sdfSlice(atBound + [UInt8(ascii: " ")]), now: now), failSafe, "one byte over")

        let faults = [
            #""failures":[],"format":1,"lastSeen":1000,"lockedUntil":1100,"lockoutCount":65"#,
            #""failures":[],"format":1,"lastSeen":1000,"lockedUntil":1100,"lockoutCount":-1"#,
            #""failures":[],"format":1,"lastSeen":1000,"lockedUntil":1100,"lockoutCount":1e30"#,
            #""failures":[],"format":2,"lastSeen":1000,"lockedUntil":1100,"lockoutCount":1"#,
            #""failures":[],"lastSeen":1000,"lockedUntil":1100,"lockoutCount":1"#,
            #""failures":[1e13],"format":1,"lastSeen":1000,"lockoutCount":1"#,
            #""failures":[2000],"format":1,"lastSeen":1000,"lockoutCount":1"#,
            #""failures":[],"format":1,"lockedUntil":1100,"lockoutCount":1"#,
            #""failures":[],"format":1,"lastSeen":-1e13,"lockoutCount":1"#,
            #""failures":"none","format":1,"lockoutCount":1"#,
            #""failures":\#(String(repeating: "[", count: 2000)),"format":1,"lockoutCount":1"#,
        ]
        for fields in faults {
            XCTAssertEqual(PairingLedger.decode(sdfSlice(ledgerJSON(fields)), now: now), failSafe, fields)
        }
        XCTAssertEqual(PairingLedger.decode(Data([0xFF, 0x00]), now: .nan), PairingLedger.failSafe(now: .nan))

        let many = (0..<40).map { String($0) }.joined(separator: ",")
        let trimmed = PairingLedger.decode(sdfSlice(ledgerJSON(#""failures":[\#(many)],"format":1,"lastSeen":1000,"lockoutCount":0"#)),
                                           now: now)
        XCTAssertEqual(trimmed.failures, (8..<40).map { Double($0) }, "only the newest 32 are kept")
        let far = PairingLedger.decode(sdfSlice(ledgerJSON(#""failures":[],"format":1,"lastSeen":1000,"lockedUntil":1e11,"lockoutCount":3"#)),
                                       now: now)
        XCTAssertEqual(far.remainingLockout(now: now), PairingLedger.Policy().maximumLockout, "shortened, not ended")
    }

    func testPairingLedgerDamagedStorageAndExtremeClocks() {
        let policy = PairingLedger.Policy()
        var lockedLedger = PairingLedger()
        for second in 0..<5 { lockedLedger.recordFailure(now: 1000 + Double(second)) }
        XCTAssertTrue(lockedLedger.isLocked(now: 1010))
        let corpus: [[UInt8]] = [
            [UInt8](PairingLedger().encoded()),
            [UInt8](lockedLedger.encoded()),
            [UInt8](PairingLedger.failSafe(now: 50).encoded()),
            Array(#"{"failures":[1,2,3,999.5],"format":1,"lastSeen":1000,"lockedUntil":2000,"lockoutCount":64}"#.utf8),
        ]
        let clocks: [TimeInterval] = [1000, 0, -1e12, 1e12, .nan, .infinity, -.infinity, 1e300, -1e300]
        var source = SDFSource(seed: 0x5DF_1ED6)
        for iteration in 0..<1_500 {
            let randomCount = source.below(64) + 1
            let input = iteration % 7 == 0 ? source.bytes(randomCount) : source.mutateAny(corpus)
            let now = clocks[iteration % clocks.count]
            let ledger = PairingLedger.decode(Data(input), now: now)
            XCTAssertEqual(ledger, PairingLedger.decode(sdfSlice(input), now: now), "iteration \(iteration): sliced")
            XCTAssertEqual(ledger, PairingLedger.decode(Data(input), now: now), "iteration \(iteration): deterministic")
            XCTAssertTrue((0...PairingLedger.maximumLockoutCount).contains(ledger.lockoutCount), "iteration \(iteration)")
            XCTAssertLessThanOrEqual(ledger.failures.count, PairingLedger.maximumStoredFailures, "iteration \(iteration)")
            XCTAssertLessThanOrEqual(ledger.remainingLockout(now: now), policy.maximumLockout + 1, "iteration \(iteration)")

            // Whatever loads, the clock may then do anything without a trap or a runaway count.
            var driven = ledger
            for step in 0..<6 {
                let time = clocks[(iteration + step * 5) % clocks.count]
                driven.observe(now: time)
                driven.recordFailure(now: time, policy: policy)
                _ = driven.isLocked(now: time)
                XCTAssertTrue((0...PairingLedger.maximumLockoutCount).contains(driven.lockoutCount), "iteration \(iteration)")
                XCTAssertLessThanOrEqual(driven.failures.count, PairingLedger.maximumStoredFailures, "iteration \(iteration)")
            }
            _ = PairingLedger.decode(driven.encoded(), now: 1000)
        }
    }
}
