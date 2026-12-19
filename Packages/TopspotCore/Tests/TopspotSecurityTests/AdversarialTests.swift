import Crypto
import Foundation
import XCTest
import TopspotCore
@testable import TopspotSecurity

/// SplitMix64 with a fixed seed per test: every run feeds the same inputs, and a failure
/// names a reproducible iteration. Nothing here reads the system random source.
private struct AdversaryRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int {
        guard bound > 0 else { return 0 }
        return Int(next() % UInt64(bound))
    }

    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next()) }

    mutating func bytes(_ count: Int) -> Data {
        var data = Data(capacity: max(0, count))
        for _ in 0..<max(0, count) { data.append(byte()) }
        return data
    }

    mutating func bytes(upTo maximum: Int) -> Data {
        let count = below(maximum + 1)
        return bytes(count)
    }

    mutating func pick(_ corpus: [Data]) -> Data { corpus[below(corpus.count)] }

    mutating func mutateAny(_ corpus: [Data]) -> Data {
        let input = pick(corpus)
        return mutate(input, corpus: corpus)
    }

    /// One to four structural mutations: bit flips, boundary bytes, insertions, deletions,
    /// truncation, duplication and splicing with another corpus entry.
    mutating func mutate(_ input: Data, corpus: [Data]) -> Data {
        var bytes = [UInt8](input)
        let rounds = 1 + below(4)
        for _ in 0..<rounds {
            switch below(8) {
            case 0:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let bit = UInt8(1) << UInt8(below(8))
                    bytes[at] ^= bit
                }
            case 1:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let boundary: [UInt8] = [0x00, 0x01, 0x7F, 0x80, 0xFF]
                    bytes[at] = boundary[below(boundary.count)]
                }
            case 2:
                let at = below(bytes.count + 1)
                let length = 1 + below(16)
                let extra = [UInt8](self.bytes(length))
                bytes.insert(contentsOf: extra, at: at)
            case 3:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(16))
                    bytes.removeSubrange(at..<(at + count))
                }
            case 4:
                let keep = below(bytes.count + 1)
                bytes = Array(bytes.prefix(keep))
            case 5:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(32))
                    let slice = Array(bytes[at..<(at + count)])
                    let target = below(bytes.count + 1)
                    bytes.insert(contentsOf: slice, at: target)
                }
            case 6:
                if !corpus.isEmpty {
                    let other = [UInt8](pick(corpus))
                    let cut = below(bytes.count + 1)
                    let from = below(other.count + 1)
                    bytes = Array(bytes[..<cut]) + Array(other[from...])
                }
            default:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let value = byte()
                    bytes[at] = value
                }
            }
        }
        return Data(bytes)
    }
}

private func fixedKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

/// `[length:2][message]`, the stream framing of a data-link handshake message or record.
private func frame(_ message: Data) -> Data {
    Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message
}

private struct SteadyRandom: RandomSource {
    mutating func nextUnit() -> Double { 0.5 }
}

/// One of every control message, including a stale decision and settings a hostile peer might push.
private let everyControlMessage: [ControlMessage] = [
    .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi, .usb])),
    .settings(SessionSettings(mode: .usbOnly, requireCellularEgress: false)),
    .proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi)),
    .proposeMode(ModeProposal(id: 2, mode: .bluetoothOnly, transport: .bluetooth)),
    .proposeMode(ModeProposal(id: 3, mode: .usbOnly, transport: .usb)),
    .modeDecision(ModeDecision(proposalID: 1, accepted: true)),
    .gatewayStatus(GatewayStatus(cellularAvailable: false)),
    .goodbye,
]

/// S1.2 negative testing: deterministic fuzzing of the security decoders and adversarial
/// protocol runs (replay, reflection, revoked keys, cross-session and cross-transport data
/// links, swapped roles, truncation, bit flips, control before authentication).
/// TopspotCore's own decoders are fuzzed in `FuzzTests`. See docs/SECURITY.md.
final class AdversarialTests: XCTestCase {
    private let mac = DeviceIdentity(privateKey: fixedKey(0x11))
    private let phone = DeviceIdentity(privateKey: fixedKey(0x22))
    private let otherMac = DeviceIdentity(privateKey: fixedKey(0x33))
    private let sessionHash = Data(repeating: 0xA5, count: 32)

    /// A data-link transport pair from fixed static and ephemeral keys, so sealed records
    /// are the same on every run.
    private func fixedLinks(transport: TransportKind = .peerWiFi) throws -> (client: NoiseTransport, gateway: NoiseTransport) {
        let prologue = DataLinkBinding.prologue(sessionHash: sessionHash, transport: transport)
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: mac.privateKey, remoteStatic: phone.publicKey,
                                             prologue: prologue, ephemeral: fixedKey(0x44))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: phone.privateKey, remoteStatic: mac.publicKey,
                                             prologue: prologue, ephemeral: fixedKey(0x55))
        let first = try initiator.writeFirst()
        _ = try responder.readFirst(first)
        let (reply, gateway) = try responder.writeSecond()
        let (_, client) = try initiator.readSecond(reply)
        return (client, gateway)
    }

    private func establishedControl() throws -> (SecureControlInitiator, SecureControlResponder) {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [otherMac.publicKey, mac.publicKey])
        let first = try client.start()
        guard case .reply(let reply) = try gateway.receive(first) else { throw SecureControlError.unexpectedMessage }
        XCTAssertNil(try client.receive(reply))
        return (client, gateway)
    }

    // MARK: - Fuzzing

    func testPairingMessageDecoderAcceptsOnlyCanonicalEncodings() {
        var random = AdversaryRandom(seed: 0x9A1_2E55)
        let commitBody = random.bytes(32)
        let offerBody = random.bytes(80)
        let revealBody = random.bytes(80)
        let confirmBody = random.bytes(32)
        let corpus = [
            PairingMessage.commit(commitBody).encoded(),
            PairingMessage.offer(offerBody).encoded(),
            PairingMessage.reveal(revealBody).encoded(),
            PairingMessage.confirm(confirmBody).encoded(),
            PairingMessage.abort.encoded(),
        ]
        var accepted = 0
        for iteration in 0..<6_000 {
            let input = iteration % 3 == 0 ? random.bytes(upTo: 99) : random.mutateAny(corpus)
            do {
                let message = try PairingMessage(decoding: input)
                accepted += 1
                XCTAssertEqual(message.encoded(), input, "iteration \(iteration): only canonical encodings decode")
                XCTAssertTrue(PairingMessage.isPairing(input), "iteration \(iteration)")
            } catch {
                XCTAssertEqual(error as? PairingError, .invalidMessage, "iteration \(iteration)")
            }
        }
        XCTAssertGreaterThan(accepted, 0)
    }

    func testSealedRecordCodecNeverDeliversForgedPlaintext() throws {
        let (clientLink, gatewayLink) = try fixedLinks()
        var sender = SealedRecordCodec(link: clientLink)
        let plaintexts = [Data("alpha".utf8), Data(repeating: 0x42, count: 300), Data(), Data("omega".utf8)]
        var stream = Data()
        var corpus: [Data] = []
        for plaintext in plaintexts {
            let record = try sender.encode(plaintext)
            corpus.append(record)
            stream.append(record)
        }
        var random = AdversaryRandom(seed: 0x5EA1_ED)
        let bound = 4_096
        for iteration in 0..<2_000 {
            let input = iteration == 0 ? stream : random.mutate(stream, corpus: corpus)
            var receiver = SealedRecordCodec(link: gatewayLink, maximumBuffered: bound)
            var delivered: [Data] = []
            var offset = input.startIndex
            while offset < input.endIndex {
                let end = input.index(offset, offsetBy: min(1 + random.below(64), input.endIndex - offset))
                do {
                    let records = try receiver.decode(Data(input[offset..<end]))
                    delivered += records
                } catch {
                    XCTAssertTrue(error is NoiseError, "iteration \(iteration): \(error)")
                    XCTAssertThrowsError(try receiver.decode(Data()), "iteration \(iteration): failure must stick")
                    break
                }
                XCTAssertLessThanOrEqual(receiver.bufferedBytes, bound, "iteration \(iteration)")
                offset = end
            }
            // Anything delivered is the genuine plaintext, in order: no forgery, no reordering, no repeat.
            XCTAssertLessThanOrEqual(delivered.count, plaintexts.count, "iteration \(iteration)")
            XCTAssertEqual(delivered, Array(plaintexts.prefix(delivered.count)), "iteration \(iteration)")
            if iteration == 0 { XCTAssertEqual(delivered, plaintexts) }
        }
    }

    /// The gateway becomes ready only on the genuine message 1 followed by the genuine key
    /// confirmation (S1.4). Fixed ephemeral keys on both ends make the confirmation the same
    /// on every run, so mutations reach both stages.
    func testStreamResponderEstablishesOnlyOnTheGenuineFirstMessage() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                             transport: .peerWiFi, ephemeral: fixedKey(0x44))
        let first = client.takeOutput()
        var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: sessionHash,
                                                transport: .peerWiFi, ephemeral: fixedKey(0x44))
        XCTAssertEqual(first, frame(try initiator.start()), "the session frames the bare handshake message")
        var reference = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                                armed: .peerWiFi, ephemeral: fixedKey(0x55))
        XCTAssertEqual(try reference.receive(first), [])
        XCTAssertEqual(try client.receive(reference.takeOutput()), [])
        let confirmation = client.takeOutput()
        XCTAssertEqual(try reference.receive(confirmation), [])
        XCTAssertTrue(reference.isEstablished)
        let genuine = first + confirmation
        var random = AdversaryRandom(seed: 0xDA7A_11)
        let noise = random.bytes(48)
        let corpus = [genuine, frame(noise)]
        var established = 0
        for iteration in 0..<1_500 {
            let input: Data
            switch iteration % 5 {
            case 0: input = random.bytes(upTo: 79)
            case 1: input = frame(random.bytes(upTo: 119))
            default: input = random.mutateAny(corpus)
            }
            var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                                  armed: .peerWiFi, ephemeral: fixedKey(0x55))
            var failed = false
            var offset = input.startIndex
            while offset < input.endIndex {
                let end = input.index(offset, offsetBy: min(1 + random.below(32), input.endIndex - offset))
                do {
                    let delivered = try gateway.receive(Data(input[offset..<end]))
                    XCTAssertEqual(delivered, [], "iteration \(iteration): application data without a genuine record")
                } catch {
                    failed = true
                    break
                }
                offset = end
            }
            let startsGenuine = input.count >= genuine.count && Data(input.prefix(genuine.count)) == genuine
            let startsWithFirst = input.count >= first.count && Data(input.prefix(first.count)) == first
            if gateway.isEstablished {
                established += 1
                XCTAssertTrue(startsGenuine, "iteration \(iteration): established on a forged handshake or confirmation")
            }
            if !startsGenuine {
                XCTAssertFalse(gateway.isEstablished, "iteration \(iteration)")
            }
            if !startsWithFirst {
                XCTAssertFalse(gateway.isAwaitingConfirmation, "iteration \(iteration)")
                XCTAssertEqual(gateway.takeOutput(), Data(), "iteration \(iteration): replied to a forged handshake")
            }
            if failed {
                XCTAssertFalse(gateway.isEstablished, "iteration \(iteration)")
                XCTAssertThrowsError(try gateway.receive(genuine), "iteration \(iteration): a failed session stays failed")
            }
        }
        XCTAssertGreaterThan(established, 0, "the genuine first message must still be accepted")
        var plain = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                            armed: .peerWiFi, ephemeral: fixedKey(0x55))
        XCTAssertEqual(try plain.receive(genuine), [])
        XCTAssertTrue(plain.isEstablished, "the genuine message 1 and confirmation in one read")
    }

    /// After a genuine message 1, only the genuine key confirmation makes the gateway ready:
    /// fuzzed confirmations, records that are not the confirmation, and anything sent before
    /// it fail the session for good and deliver nothing (S1.4, SECURITY gap 11).
    func testStreamResponderBecomesReadyOnlyOnTheGenuineConfirmation() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                             transport: .usb, ephemeral: fixedKey(0x44))
        let first = client.takeOutput()
        var answered = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                               armed: .usb, ephemeral: fixedKey(0x55))
        XCTAssertEqual(try answered.receive(first), [])
        XCTAssertTrue(answered.isAwaitingConfirmation)
        XCTAssertFalse(answered.isEstablished)
        XCTAssertEqual(try client.receive(answered.takeOutput()), [])
        let confirmation = client.takeOutput()
        let payload = Data("CONNECT example.org:443 HTTP/1.1\r\n".utf8)
        try client.send(payload)
        let record = client.takeOutput()
        var random = AdversaryRandom(seed: 0xC0_F1_2A)
        var ready = 0
        for iteration in 0..<1_500 {
            let input = iteration == 0 ? confirmation + record : random.mutate(confirmation + record, corpus: [confirmation, record])
            var gateway = answered
            var delivered: [Data] = []
            var offset = input.startIndex
            var failed = false
            while offset < input.endIndex {
                let end = input.index(offset, offsetBy: min(1 + random.below(24), input.endIndex - offset))
                do {
                    delivered += try gateway.receive(Data(input[offset..<end]))
                } catch {
                    failed = true
                    break
                }
                offset = end
            }
            let startsConfirmed = input.count >= confirmation.count && Data(input.prefix(confirmation.count)) == confirmation
            if gateway.isEstablished {
                ready += 1
                XCTAssertTrue(startsConfirmed, "iteration \(iteration): ready without the genuine confirmation")
            }
            if !startsConfirmed {
                XCTAssertFalse(gateway.isEstablished, "iteration \(iteration)")
                XCTAssertEqual(delivered, [], "iteration \(iteration): data before the confirmation")
                XCTAssertThrowsError(try gateway.send(Data([1])), "iteration \(iteration): sent before ready")
            }
            XCTAssertEqual(delivered, Array([payload].prefix(delivered.count)), "iteration \(iteration): forged plaintext")
            if failed {
                XCTAssertFalse(gateway.isEstablished, "iteration \(iteration)")
                XCTAssertThrowsError(try gateway.receive(confirmation), "iteration \(iteration): a failed session stays failed")
            }
            if iteration == 0 { XCTAssertEqual(delivered, [payload]) }
        }
        XCTAssertGreaterThan(ready, 0)

        // The client's first record without the confirmation, and the confirmation twice.
        var skipped = answered
        XCTAssertThrowsError(try skipped.receive(Data(record))) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertFalse(skipped.isEstablished)
        var twice = answered
        XCTAssertThrowsError(try twice.receive(confirmation + confirmation)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertFalse(twice.isEstablished)
    }

    func testStreamInitiatorRejectsFuzzedReplies() throws {
        var random = AdversaryRandom(seed: 0x1217_1A70)
        for iteration in 0..<800 {
            var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                                 transport: .peerWiFi)
            _ = client.takeOutput()
            let input: Data
            if iteration % 2 == 0 {
                let replyLength = 48 + random.below(64)
                let reply = random.bytes(replyLength)
                input = frame(reply) + random.bytes(upTo: 63)
            } else {
                input = random.bytes(upTo: 199)
            }
            var delivered: [Data] = []
            do { delivered = try client.receive(input) } catch {}
            XCTAssertFalse(client.isEstablished, "iteration \(iteration)")
            XCTAssertEqual(delivered, [], "iteration \(iteration)")
            XCTAssertThrowsError(try client.send(Data([1])), "iteration \(iteration): nothing is sent unbound")
        }
    }

    func testControlResponderEstablishesOnlyOnTheGenuineHandshake() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey, ephemeral: fixedKey(0x44))
        let genuine = try client.start()
        var random = AdversaryRandom(seed: 0xC0_47_20_1)
        for iteration in 0..<1_000 {
            let input = iteration % 4 == 0 ? random.bytes(upTo: 99) : random.mutate(genuine, corpus: [genuine])
            var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [otherMac.publicKey, mac.publicKey])
            do {
                let output = try gateway.receive(input)
                guard case .reply = output else {
                    XCTFail("iteration \(iteration): control output before any handshake")
                    continue
                }
                XCTAssertEqual(input, genuine, "iteration \(iteration): handshake accepted from forged bytes")
                XCTAssertEqual(gateway.peer, mac.peerID)
            } catch {
                XCTAssertFalse(gateway.isEstablished, "iteration \(iteration)")
                XCTAssertNil(gateway.peer, "iteration \(iteration)")
            }
        }
    }

    // MARK: - Replay

    /// Noise KK message 1 carries no freshness from the responder, so a recorded one is
    /// answered again. The answer is useless to the attacker: it yields a different session
    /// that neither recorded nor forged traffic can enter. The gateway app still names the
    /// peer on message 1 alone; docs/SECURITY.md lists that as an open gap.
    func testReplayedControlHandshakeYieldsNoUsableSession() throws {
        var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        let first = try client.start()
        guard case .reply(let reply) = try gateway.receive(first) else { return XCTFail("no reply") }
        XCTAssertNil(try client.receive(reply))
        let goodbye = try ControlCodec.encode(.goodbye)
        let sealed = try client.seal(goodbye)
        XCTAssertEqual(try gateway.receive(sealed), .control(goodbye))

        var replayed = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        guard case .reply(let replayReply) = try replayed.receive(first) else { return XCTFail("no reply") }
        XCTAssertEqual(replayed.peer, mac.peerID, "documented gap: the peer is named before key confirmation")
        XCTAssertNotEqual(replayed.sessionHash, client.sessionHash)
        XCTAssertThrowsError(try replayed.receive(sealed)) { XCTAssertEqual($0 as? SecureControlError, .decryptFailed) }
        var random = AdversaryRandom(seed: 0xF0_26_ED)
        for _ in 0..<64 {
            let length = 16 + random.below(64)
            let forged = Data([SecureEnvelope.sealed.rawValue]) + random.bytes(length)
            XCTAssertThrowsError(try replayed.receive(forged))
        }
        XCTAssertThrowsError(try client.receive(replayReply)) {
            XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage)
        }

        // A recorded message 2 depends on the Mac's ephemeral key, so a new Mac session refuses it.
        var fresh = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        _ = try fresh.start()
        XCTAssertThrowsError(try fresh.receive(reply)) { XCTAssertEqual($0 as? SecureControlError, .handshakeFailed) }
        XCTAssertFalse(fresh.isEstablished)
    }

    func testReplayedDataLinkStreamDeliversNothing() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                             transport: .peerWiFi)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                              armed: .peerWiFi)
        var captured = client.takeOutput()
        XCTAssertEqual(try gateway.receive(captured), [])
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [])
        let request = Data("GET /account HTTP/1.1\r\n\r\n".utf8)
        try client.send(request)
        let records = client.takeOutput()
        XCTAssertEqual(try gateway.receive(records), [request])
        captured.append(records)

        // Replayed whole into a later gateway session, even one reusing the same session hash.
        var later = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                            armed: .peerWiFi)
        XCTAssertThrowsError(try later.receive(captured))
        XCTAssertFalse(later.isEstablished)
        XCTAssertThrowsError(try later.receive(Data()), "a failed session stays failed")
        // Replayed into the live session.
        XCTAssertThrowsError(try gateway.receive(records))
        XCTAssertFalse(gateway.isEstablished)
    }

    func testReplayedPairingMessagesAreRefused() throws {
        var macSide = PairingInitiator(localStatic: mac.privateKey, ephemeral: fixedKey(0x61),
                                       nonce: Data(repeating: 1, count: 16))
        var phoneSide = PairingResponder(localStatic: phone.privateKey, ephemeral: fixedKey(0x62),
                                         nonce: Data(repeating: 2, count: 16))
        let commit = try macSide.commit()
        let offer = try phoneSide.respond(toCommitment: commit)
        let (reveal, macOutcome) = try macSide.reveal(after: offer)
        let phoneOutcome = try phoneSide.finish(reveal: reveal)
        XCTAssertEqual(macOutcome.code, phoneOutcome.code)

        // Each step runs once.
        XCTAssertThrowsError(try macSide.commit()) { XCTAssertEqual($0 as? PairingError, .wrongState) }
        XCTAssertThrowsError(try macSide.reveal(after: offer)) { XCTAssertEqual($0 as? PairingError, .wrongState) }
        XCTAssertThrowsError(try phoneSide.respond(toCommitment: commit)) { XCTAssertEqual($0 as? PairingError, .wrongState) }
        XCTAssertThrowsError(try phoneSide.finish(reveal: reveal)) { XCTAssertEqual($0 as? PairingError, .wrongState) }

        // A recorded commit and reveal replayed into a later pairing pass the commitment check,
        // but the attacker cannot derive that pairing's keys, so the old confirmation fails.
        var laterPhone = PairingResponder(localStatic: phone.privateKey, ephemeral: fixedKey(0x63),
                                          nonce: Data(repeating: 3, count: 16))
        _ = try laterPhone.respond(toCommitment: commit)
        let laterOutcome = try laterPhone.finish(reveal: reveal)
        XCTAssertThrowsError(try laterOutcome.verifyPeerConfirmation(macOutcome.confirmation())) {
            XCTAssertEqual($0 as? PairingError, .confirmationMismatch)
        }
        var confirmation = PairingConfirmation(outcome: laterOutcome, now: 0)
        _ = confirmation.userAnswered(codesMatch: true, now: 1)
        XCTAssertEqual(confirmation.receivedPeerConfirmation(macOutcome.confirmation(), now: 2), [.abort])
        XCTAssertEqual(confirmation.state, .failed(.badPeerConfirmation))

        // An old reveal does not open a new commitment.
        var freshPhone = PairingResponder(localStatic: phone.privateKey, ephemeral: fixedKey(0x64),
                                          nonce: Data(repeating: 4, count: 16))
        var attacker = PairingInitiator(localStatic: otherMac.privateKey, ephemeral: fixedKey(0x65),
                                        nonce: Data(repeating: 5, count: 16))
        let attackerCommit = try attacker.commit()
        _ = try freshPhone.respond(toCommitment: attackerCommit)
        XCTAssertThrowsError(try freshPhone.finish(reveal: reveal)) {
            XCTAssertEqual($0 as? PairingError, .commitmentMismatch)
        }

        // A recorded phone offer replayed to a later Mac pairing gives keys the old phone
        // confirmation does not match.
        var laterMac = PairingInitiator(localStatic: mac.privateKey, ephemeral: fixedKey(0x66),
                                        nonce: Data(repeating: 6, count: 16))
        _ = try laterMac.commit()
        let (_, laterMacOutcome) = try laterMac.reveal(after: offer)
        XCTAssertThrowsError(try laterMacOutcome.verifyPeerConfirmation(phoneOutcome.confirmation())) {
            XCTAssertEqual($0 as? PairingError, .confirmationMismatch)
        }
    }

    // MARK: - Reflection and swapped roles

    func testReflectedConfirmationsAreRefused() throws {
        var macSide = PairingInitiator(localStatic: mac.privateKey, ephemeral: fixedKey(0x71),
                                       nonce: Data(repeating: 7, count: 16))
        var phoneSide = PairingResponder(localStatic: phone.privateKey, ephemeral: fixedKey(0x72),
                                         nonce: Data(repeating: 8, count: 16))
        let offer = try phoneSide.respond(toCommitment: try macSide.commit())
        let (reveal, macOutcome) = try macSide.reveal(after: offer)
        let phoneOutcome = try phoneSide.finish(reveal: reveal)

        XCTAssertThrowsError(try macOutcome.verifyPeerConfirmation(macOutcome.confirmation())) {
            XCTAssertEqual($0 as? PairingError, .confirmationMismatch)
        }
        XCTAssertThrowsError(try phoneOutcome.verifyPeerConfirmation(phoneOutcome.confirmation())) {
            XCTAssertEqual($0 as? PairingError, .confirmationMismatch)
        }
        XCTAssertNoThrow(try phoneOutcome.verifyPeerConfirmation(macOutcome.confirmation()))

        var macFlow = PairingConfirmation(outcome: macOutcome, now: 0)
        let macActions = macFlow.userAnswered(codesMatch: true, now: 1)
        guard case .sendConfirmation(let own)? = macActions.first else { return XCTFail("no confirmation sent") }
        XCTAssertEqual(macFlow.receivedPeerConfirmation(own, now: 2), [.abort])
        XCTAssertEqual(macFlow.state, .failed(.badPeerConfirmation))

        // Reflected before the local user answers: held, then refused, never stored.
        var phoneFlow = PairingConfirmation(outcome: phoneOutcome, now: 0)
        XCTAssertEqual(phoneFlow.receivedPeerConfirmation(phoneOutcome.confirmation(), now: 1), [])
        let phoneActions = phoneFlow.userAnswered(codesMatch: true, now: 2)
        XCTAssertEqual(phoneActions.last, .abort)
        XCTAssertFalse(phoneActions.contains { action in
            if case .store = action { return true }
            return false
        })
        XCTAssertEqual(phoneFlow.state, .failed(.badPeerConfirmation))
    }

    func testSwappedRolesAndReflectedMessagesAreRefused() throws {
        // Noise: each role performs only its own steps, and reflected messages do not open.
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: mac.privateKey, remoteStatic: phone.publicKey,
                                             prologue: topspotPrologue, ephemeral: fixedKey(0x44))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: phone.privateKey, remoteStatic: mac.publicKey,
                                             prologue: topspotPrologue, ephemeral: fixedKey(0x55))
        XCTAssertThrowsError(try responder.writeFirst()) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        XCTAssertThrowsError(try initiator.readFirst(Data(count: 48))) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        let first = try initiator.writeFirst()
        var reflectedToSender = initiator
        XCTAssertThrowsError(try reflectedToSender.readSecond(first), "the Mac's own message 1 is not a reply")
        // The same keys with the roles mirrored (the Mac as responder) do not accept it either.
        var mirrored = try NoiseKKHandshake(role: .responder, localStatic: mac.privateKey, remoteStatic: phone.publicKey,
                                            prologue: topspotPrologue)
        XCTAssertThrowsError(try mirrored.readFirst(first))
        _ = try responder.readFirst(first)
        let (second, phoneTransport) = try responder.writeSecond()
        var responderCopy = responder
        XCTAssertThrowsError(try responderCopy.readSecond(second)) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        let (_, macTransport) = try initiator.readSecond(second)

        var macLink = macTransport, phoneLink = phoneTransport
        let toPhone = try macLink.seal(Data("to the phone".utf8))
        var reflected = macLink
        XCTAssertThrowsError(try reflected.open(toPhone)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertEqual(try phoneLink.open(toPhone), Data("to the phone".utf8))

        // Control channel: envelopes are role-specific and sealed messages do not reflect.
        var (client, gateway) = try establishedControl()
        var lone = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        let loneFirst = try lone.start()
        XCTAssertThrowsError(try lone.receive(loneFirst)) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
        var idle = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
        let fakeSecond = Data([SecureEnvelope.handshakeSecond.rawValue]) + Data(count: 48)
        XCTAssertThrowsError(try idle.receive(fakeSecond)) { XCTAssertEqual($0 as? SecureControlError, .unexpectedMessage) }
        let goodbye = try ControlCodec.encode(.goodbye)
        let sealed = try client.seal(goodbye)
        XCTAssertThrowsError(try client.receive(sealed)) { XCTAssertEqual($0 as? SecureControlError, .decryptFailed) }
        let answer = try gateway.seal(goodbye)
        XCTAssertThrowsError(try gateway.receive(answer)) { XCTAssertEqual($0 as? SecureControlError, .decryptFailed) }
        XCTAssertEqual(try gateway.receive(sealed), .control(goodbye))
        XCTAssertEqual(try client.receive(answer), goodbye)

        // Data links: the Mac's first message reflected back to it, or to a Mac-side responder
        // with mirrored keys, does not bind; nor does the phone posing as the client.
        var dataClient = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                                 transport: .peerWiFi)
        let dataFirst = dataClient.takeOutput()
        var mirroredGateway = try SecureStreamSession(responder: mac, clientKey: phone.publicKey, sessionHash: sessionHash,
                                                      armed: .peerWiFi)
        XCTAssertThrowsError(try mirroredGateway.receive(dataFirst))
        XCTAssertThrowsError(try dataClient.receive(dataFirst))
        var phoneAsClient = try SecureStreamSession(initiator: phone, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                                    transport: .peerWiFi)
        var realGateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                                  armed: .peerWiFi)
        XCTAssertThrowsError(try realGateway.receive(phoneAsClient.takeOutput()))
    }

    // MARK: - Revocation and binding

    func testHandshakeFromARevokedKeyIsRefused() throws {
        let store = InMemoryDeviceStore()
        try store.saveIdentity(phone)
        try store.addPaired(publicKey: mac.publicKey)
        try store.addPaired(publicKey: otherMac.publicKey)
        try store.revoke(mac.peerID)
        XCTAssertEqual(try store.pairedPeers(), [otherMac.peerID])
        XCTAssertNil(try store.publicKey(for: mac.peerID), "no key left to arm a data link for")

        var gateway = SecureControlResponder(identity: try store.identity(), pairedPublicKeys: try store.pairedKeys())
        var revoked = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
        XCTAssertThrowsError(try gateway.receive(try revoked.start())) {
            XCTAssertEqual($0 as? SecureControlError, .unknownPeer)
        }
        XCTAssertFalse(gateway.isEstablished)
        var stillPaired = try SecureControlInitiator(identity: otherMac, peerPublicKey: phone.publicKey)
        guard case .reply = try gateway.receive(try stillPaired.start()) else { return XCTFail("paired Mac refused") }
        XCTAssertEqual(gateway.peer, otherMac.peerID)

        // A data link from the revoked Mac does not bind to a session armed for another client.
        var dataGateway = try SecureStreamSession(responder: phone, clientKey: otherMac.publicKey,
                                                  sessionHash: sessionHash, armed: .peerWiFi)
        var revokedData = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                                  transport: .peerWiFi)
        XCTAssertThrowsError(try dataGateway.receive(revokedData.takeOutput()))

        // The machines refuse a revoked peer immediately and afterwards.
        var gatewayMachine = GatewayMachine(pairedClients: [mac.peerID, otherMac.peerID], localTransports: [.bluetooth, .peerWiFi])
        _ = gatewayMachine.handle(.userStart, now: 0)
        _ = gatewayMachine.handle(.controlConnected, now: 0)
        _ = gatewayMachine.handle(.clientAuthenticated(mac.peerID), now: 0)
        _ = gatewayMachine.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gatewayMachine.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gatewayMachine.handle(.clientRevoked(mac.peerID), now: 2), [.closeData(.peerWiFi), .disconnectControl])
        _ = gatewayMachine.handle(.controlConnected, now: 3)
        XCTAssertEqual(gatewayMachine.handle(.clientAuthenticated(mac.peerID), now: 3), [])
        XCTAssertEqual(gatewayMachine.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .peerWiFi))), now: 3), [])
        XCTAssertEqual(gatewayMachine.handle(.dataLinkBound(.peerWiFi), now: 3), [.closeData(.peerWiFi)])
        XCTAssertNil(gatewayMachine.active)

        var client = SessionMachine(pairedPeers: [phone.peerID], localTransports: [.bluetooth, .peerWiFi], random: SteadyRandom())
        _ = client.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = client.handle(.userConnect(phone.peerID), now: 0)
        _ = client.handle(.controlConnected(phone.peerID), now: 0)
        _ = client.handle(.peerAuthenticated(phone.peerID), now: 0)
        XCTAssertEqual(client.handle(.peerRevoked(phone.peerID), now: 1), [.disconnectControl])
        XCTAssertEqual(client.handle(.userConnect(phone.peerID), now: 2), [])
        XCTAssertEqual(client.handle(.peerAuthenticated(phone.peerID), now: 2), [])
        XCTAssertEqual(client.status, .authenticationRequired)
    }

    func testDataLinkBindsOnlyToItsOwnSessionTransportAndDevice() throws {
        let (controlA, _) = try establishedControl()
        let (controlB, _) = try establishedControl()
        let hashA = try XCTUnwrap(controlA.sessionHash)
        let hashB = try XCTUnwrap(controlB.sessionHash)
        XCTAssertNotEqual(hashA, hashB, "each control session has its own hash")
        let presentedHashes: [(Data, String)] = [(hashA, "this session"), (hashB, "another session")]
        for presented in TransportKind.allCases {
            for armed in TransportKind.allCases {
                for (clientHash, label) in presentedHashes {
                    var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: clientHash,
                                                         transport: presented)
                    var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: hashA,
                                                          armed: armed)
                    let shouldBind = presented == armed && clientHash == hashA
                    do {
                        _ = try gateway.receive(client.takeOutput())
                        _ = try client.receive(gateway.takeOutput())
                        XCTAssertEqual(try gateway.receive(client.takeOutput()), [], "the key confirmation")
                        XCTAssertTrue(shouldBind, "\(presented) bound while \(armed) was armed, \(label)")
                        XCTAssertTrue(client.isEstablished && gateway.isEstablished)
                    } catch {
                        XCTAssertFalse(shouldBind, "\(presented) armed \(armed), \(label): \(error)")
                        XCTAssertFalse(gateway.isEstablished)
                    }
                }
            }
        }
        // Another paired Mac presenting this session's hash.
        var stranger = try SecureStreamSession(initiator: otherMac, gatewayKey: phone.publicKey, sessionHash: hashA,
                                               transport: .peerWiFi)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: hashA, armed: .peerWiFi)
        XCTAssertThrowsError(try gateway.receive(stranger.takeOutput()))
    }

    // MARK: - Record integrity

    func testBitFlipAtEveryPositionOfOneSealedRecordIsRejected() throws {
        let (clientLink, gatewayLink) = try fixedLinks()
        var sender = SealedRecordCodec(link: clientLink)
        let secret = Data("CONNECT example.org:443 HTTP/1.1\r\n".utf8)
        let record = try sender.encode(secret)
        var clean = SealedRecordCodec(link: gatewayLink)
        XCTAssertEqual(try clean.decode(record), [secret])
        for position in 0..<record.count {
            for bit in 0..<8 {
                var flipped = record
                flipped[flipped.startIndex + position] ^= UInt8(1) << UInt8(bit)
                var receiver = SealedRecordCodec(link: gatewayLink)
                if position < 2 {
                    // Length prefix: refused, or the codec waits for bytes that never come.
                    if let records = try? receiver.decode(flipped) {
                        XCTAssertEqual(records, [], "length byte \(position) bit \(bit) delivered plaintext")
                    }
                } else {
                    XCTAssertThrowsError(try receiver.decode(flipped), "byte \(position) bit \(bit)") {
                        XCTAssertEqual($0 as? NoiseError, .decryptFailed)
                    }
                }
            }
        }

        // The same for one sealed control message, envelope byte included.
        var (client, gateway) = try establishedControl()
        let control = try ControlCodec.encode(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi)))
        let sealed = try client.seal(control)
        for position in 0..<sealed.count {
            for bit in 0..<8 {
                var flipped = sealed
                flipped[flipped.startIndex + position] ^= UInt8(1) << UInt8(bit)
                XCTAssertThrowsError(try gateway.receive(flipped), "byte \(position) bit \(bit)")
            }
        }
        XCTAssertEqual(try gateway.receive(sealed), .control(control), "rejected copies did not consume the nonce")
    }

    func testTruncatedAndExtendedRecordsAreRejected() throws {
        let (clientLink, gatewayLink) = try fixedLinks()
        var sender = SealedRecordCodec(link: clientLink)
        let record = try sender.encode(Data("user data".utf8))
        let body = Data(record.dropFirst(2))

        var waiting = SealedRecordCodec(link: gatewayLink)
        XCTAssertEqual(try waiting.decode(Data(record.dropLast())), [], "a truncated record yields nothing")
        XCTAssertEqual(waiting.bufferedBytes, record.count - 1)

        var shortened = SealedRecordCodec(link: gatewayLink)
        XCTAssertThrowsError(try shortened.decode(frame(Data(body.dropLast())))) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        var extended = SealedRecordCodec(link: gatewayLink)
        XCTAssertThrowsError(try extended.decode(frame(body + Data([0])))) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        var tagless = SealedRecordCodec(link: gatewayLink)
        XCTAssertThrowsError(try tagless.decode(frame(Data(body.prefix(15))))) {
            XCTAssertEqual($0 as? NoiseError, .invalidMessage)
        }
        var empty = SealedRecordCodec(link: gatewayLink)
        XCTAssertThrowsError(try empty.decode(Data([0, 0]))) { XCTAssertEqual($0 as? NoiseError, .invalidMessage) }
        var trailing = SealedRecordCodec(link: gatewayLink)
        XCTAssertThrowsError(try trailing.decode(record + frame(Data(repeating: 0, count: 16))),
                             "a forged record after a genuine one fails the whole read")

        var oversized = gatewayLink
        XCTAssertThrowsError(try oversized.open(Data(count: NoiseKK.maximumMessageLength + 1))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        var overlong = clientLink
        XCTAssertThrowsError(try overlong.seal(Data(count: NoiseKK.maximumMessageLength - 15))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
    }

    /// Regression for a defect found here: `SealedRecordCodec` did not latch failure, and a
    /// failed open leaves the nonce where it was, so a genuine record after a rejected one
    /// was still delivered to a caller that kept reading.
    func testNoRecordIsDeliveredAfterARejectedOne() throws {
        let (clientLink, gatewayLink) = try fixedLinks()
        var sender = SealedRecordCodec(link: clientLink)
        let first = try sender.encode(Data("one".utf8))
        let second = try sender.encode(Data("two".utf8))
        let forged = frame(Data(repeating: 0x5A, count: 19))
        var receiver = SealedRecordCodec(link: gatewayLink)
        XCTAssertEqual(try receiver.decode(first), [Data("one".utf8)])
        XCTAssertThrowsError(try receiver.decode(forged)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertThrowsError(try receiver.decode(second)) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        XCTAssertEqual(receiver.bufferedBytes, 0)
    }

    /// Regression for a defect found here: the handshake reader refused any read larger than
    /// one handshake frame, so a reply arriving in the same read as more than about 1 KB of
    /// records failed the link. The handshake buffer is still bounded.
    func testHandshakeReplyCoalescedWithLargeRecordsIsDelivered() throws {
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                             transport: .usb)
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                              armed: .usb)
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        let reply = gateway.takeOutput()
        // The gateway sends only after the key confirmation; a copy of the client (same
        // state, same keys) supplies it, so the real client still reads reply and records
        // in one read.
        var copy = client
        XCTAssertEqual(try copy.receive(reply), [])
        XCTAssertEqual(try gateway.receive(copy.takeOutput()), [])
        let firstRecord = Data((0..<5_000).map { UInt8(truncatingIfNeeded: $0) })
        try gateway.send(firstRecord)
        let read = reply + gateway.takeOutput()
        XCTAssertGreaterThan(read.count, SecureStreamSession.maximumHandshakeMessage + 2)
        XCTAssertEqual(try client.receive(read), [firstRecord])

        // The same at the gateway: the confirmation and more than 1 KB of records in one read.
        var otherClient = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                                  transport: .usb)
        var otherGateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                                   armed: .usb)
        XCTAssertEqual(try otherGateway.receive(otherClient.takeOutput()), [])
        XCTAssertEqual(try otherClient.receive(otherGateway.takeOutput()), [])
        try otherClient.send(firstRecord)
        let upload = otherClient.takeOutput()
        XCTAssertGreaterThan(upload.count, SecureStreamSession.maximumHandshakeMessage + 2)
        XCTAssertEqual(try otherGateway.receive(upload), [firstRecord])
        XCTAssertTrue(otherGateway.isEstablished)

        var bounded = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                              armed: .usb)
        XCTAssertThrowsError(try bounded.receive(Data([0x04, 0x01]))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        var trickle = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                              armed: .usb)
        XCTAssertEqual(try trickle.receive(Data([0x04, 0x00])), [])
        for _ in 0..<10 { XCTAssertEqual(try trickle.receive(Data(repeating: 0, count: 100)), []) }
        XCTAssertFalse(trickle.isEstablished)
        XCTAssertThrowsError(try trickle.receive(Data(repeating: 0, count: 100)), "the complete frame is not a handshake")
    }

    // MARK: - No control before authentication

    func testSessionMachineAcceptsNoControlBeforeAuthentication() {
        let peer = phone.peerID
        var states: [(String, SessionMachine<SteadyRandom>)] = []
        var machine = SessionMachine(pairedPeers: [peer], localTransports: [.bluetooth, .peerWiFi, .usb],
                                     random: SteadyRandom())
        states.append(("stopped", machine))
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(peer), now: 0)
        states.append(("connecting control", machine))
        _ = machine.handle(.controlConnected(peer), now: 0)
        states.append(("authenticating", machine))
        var impostor = machine
        _ = impostor.handle(.peerAuthenticated(PeerID("someone-else")), now: 0)
        states.append(("another peer claimed", impostor))

        _ = machine.handle(.peerAuthenticated(peer), now: 0)
        _ = machine.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: 0)
        _ = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))), now: 0)
        guard let proposal = machine.pendingProposal else { return XCTFail("no proposal after authentication") }
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 0)
        _ = machine.handle(.dataReady(proposal.transport), now: 0)
        XCTAssertEqual(machine.active, proposal.transport)
        _ = machine.handle(.controlLost, now: 1)
        states.append(("control lost, data in grace", machine))
        _ = machine.handle(.controlConnected(peer), now: 2)
        states.append(("reconnected, not yet re-authenticated", machine))

        for (label, state) in states {
            for message in everyControlMessage {
                var copy = state
                XCTAssertEqual(copy.handle(.received(message), now: 3), [], "\(label): \(message)")
                XCTAssertEqual(copy.status, state.status, "\(label): \(message)")
                XCTAssertEqual(copy.pendingProposal, state.pendingProposal, "\(label): \(message)")
                XCTAssertEqual(copy.candidate, state.candidate, "\(label): \(message)")
                XCTAssertEqual(copy.active, state.active, "\(label): \(message)")
                XCTAssertEqual(copy.peerTransports, state.peerTransports, "\(label): \(message)")
                XCTAssertEqual(copy.cellularAvailable, state.cellularAvailable, "\(label): \(message)")
            }
            for kind in TransportKind.allCases {
                var copy = state
                XCTAssertEqual(copy.handle(.dataReady(kind), now: 3), [.closeData(kind)], "\(label): \(kind)")
                XCTAssertEqual(copy.active, state.active, "\(label): \(kind)")
            }
        }
    }

    /// Includes the regression for a defect found here: a control link that reconnected
    /// within the grace window inherited the previous authentication, so `GatewayMachine`
    /// accepted proposals, goodbyes and data links before the client authenticated again.
    func testGatewayMachineAcceptsNoControlBeforeAuthentication() {
        let client = mac.peerID
        var states: [(String, GatewayMachine)] = []
        var gateway = GatewayMachine(pairedClients: [client], localTransports: [.bluetooth, .peerWiFi, .usb])
        _ = gateway.handle(.usbAttachment(true), now: 0)
        states.append(("stopped", gateway))
        _ = gateway.handle(.userStart, now: 0)
        states.append(("advertising", gateway))
        _ = gateway.handle(.controlConnected, now: 0)
        states.append(("authenticating", gateway))
        var impostor = gateway
        _ = impostor.handle(.clientAuthenticated(PeerID("someone-else")), now: 0)
        states.append(("unpaired client claimed", impostor))

        _ = gateway.handle(.clientAuthenticated(client), now: 0)
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gateway.active, .peerWiFi)
        _ = gateway.handle(.controlLost, now: 5)
        states.append(("control lost, data in grace", gateway))
        _ = gateway.handle(.controlConnected, now: 6)
        states.append(("reconnected within grace, not re-authenticated", gateway))
        var revoked = gateway
        _ = revoked.handle(.clientAuthenticated(client), now: 6)
        _ = revoked.handle(.clientRevoked(client), now: 7)
        _ = revoked.handle(.controlConnected, now: 8)
        states.append(("client revoked", revoked))

        for (label, state) in states {
            for message in everyControlMessage {
                var copy = state
                XCTAssertEqual(copy.handle(.received(message), now: 9), [], "\(label): \(message)")
                XCTAssertEqual(copy.armed, state.armed, "\(label): \(message)")
                XCTAssertEqual(copy.active, state.active, "\(label): \(message)")
                XCTAssertEqual(copy.client, state.client, "\(label): \(message)")
                XCTAssertEqual(copy.status, state.status, "\(label): \(message)")
            }
            for kind in TransportKind.allCases {
                var copy = state
                XCTAssertEqual(copy.handle(.dataLinkBound(kind), now: 9), [.closeData(kind)], "\(label): \(kind)")
                XCTAssertEqual(copy.active, state.active, "\(label): \(kind)")
            }
        }

        // Once the same client authenticates again, it negotiates as before.
        XCTAssertFalse(gateway.handle(.clientAuthenticated(client), now: 7).isEmpty)
        XCTAssertEqual(gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .bluetooth))), now: 7),
                       [.armData(.bluetooth), .send(.modeDecision(ModeDecision(proposalID: 2, accepted: true))),
                        .wake(at: 7 + DataSetupDeadlines().seconds(for: .bluetooth))])  // D24 setup deadline
        XCTAssertEqual(gateway.status, .serving(client, .peerWiFi))
    }
}
