import Crypto
import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

private func confirmationTestKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

/// `[length:2][message]`.
private func framed(_ message: Data) -> Data {
    Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message
}

/// The message inside one `[length:2][message]` frame.
private func unframed(_ bytes: Data) -> Data {
    Data(bytes.dropFirst(2))
}

/// S1.4: key confirmation on stream data links (docs/SECURITY.md gap 11). The gateway (the
/// iPhone, Noise responder) is ready only once the Mac's sealed confirmation opens as the
/// first record, so a replayed handshake message 1 never makes it count a link bound.
final class KeyConfirmationTests: XCTestCase {
    private let mac = DeviceIdentity(privateKey: confirmationTestKey(0x11))
    private let phone = DeviceIdentity(privateKey: confirmationTestKey(0x22))
    private let otherMac = DeviceIdentity(privateKey: confirmationTestKey(0x33))
    private let sessionHash = Data(repeating: 0xA5, count: 32)
    private let otherSessionHash = Data(repeating: 0x5A, count: 32)

    private func client(_ transport: TransportKind = .peerWiFi, hash: Data? = nil) throws -> SecureStreamSession {
        try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: hash ?? sessionHash, transport: transport)
    }

    private func gateway(_ transport: TransportKind = .peerWiFi) throws -> SecureStreamSession {
        try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash, armed: transport)
    }

    /// Runs message 1 and message 2; returns the client's confirmation, not yet delivered.
    private func handshake(_ client: inout SecureStreamSession, _ gateway: inout SecureStreamSession) throws -> Data {
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [])
        return client.takeOutput()
    }

    // MARK: - Readiness

    func testInitiatorIsReadyOnMessageTwoAndResponderOnlyOnTheConfirmation() throws {
        var macSide = try client()
        var phoneSide = try gateway()
        XCTAssertFalse(macSide.isEstablished)
        XCTAssertEqual(try phoneSide.receive(macSide.takeOutput()), [])
        XCTAssertFalse(phoneSide.isEstablished, "message 1 alone is not enough")
        XCTAssertTrue(phoneSide.isAwaitingConfirmation)
        XCTAssertThrowsError(try phoneSide.send(Data("TSR1[]".utf8))) { XCTAssertEqual($0 as? DataLinkError, .notBound) }
        let reply = phoneSide.takeOutput()
        XCTAssertFalse(reply.isEmpty, "message 2 is still sent")
        XCTAssertEqual(try macSide.receive(reply), [])
        XCTAssertTrue(macSide.isEstablished, "the Mac is ready after message 2, as before")
        let confirmation = macSide.takeOutput()
        XCTAssertFalse(confirmation.isEmpty, "the confirmation is queued with no app send")
        XCTAssertNil(confirmation.range(of: DataLinkConfirmation.record), "the confirmation is sealed")
        XCTAssertEqual(try phoneSide.receive(confirmation), [], "the confirmation is never delivered as data")
        XCTAssertTrue(phoneSide.isEstablished)
        XCTAssertFalse(phoneSide.isAwaitingConfirmation)
        XCTAssertEqual(phoneSide.takeOutput(), Data(), "the gateway sends no confirmation of its own")
    }

    func testWireVersionTwoRefusesAVersionOneClient() throws {
        XCTAssertTrue(DataLinkBinding.prologue(sessionHash: sessionHash, transport: .usb).starts(with: Data("topspot-data-v2".utf8)))
        let v1 = Data("topspot-data-v1".utf8) + Data([UInt8(sessionHash.count)]) + sessionHash + Data(TransportKind.usb.rawValue.utf8)
        var old = try NoiseKKHandshake(role: .initiator, localStatic: mac.privateKey, remoteStatic: phone.publicKey, prologue: v1)
        var phoneSide = try gateway(.usb)
        XCTAssertThrowsError(try phoneSide.receive(framed(try old.writeFirst())))
        XCTAssertFalse(phoneSide.isEstablished)
        XCTAssertEqual(phoneSide.takeOutput(), Data())
    }

    // MARK: - Replay

    func testReplayedMessageOneNeverBecomesReady() throws {
        var macSide = try client()
        var live = try gateway()
        let recordedFirst = macSide.takeOutput()
        XCTAssertEqual(try live.receive(recordedFirst), [])
        XCTAssertEqual(try macSide.receive(live.takeOutput()), [])
        let recordedConfirmation = macSide.takeOutput()
        XCTAssertEqual(try live.receive(recordedConfirmation), [])
        XCTAssertTrue(live.isEstablished)
        try macSide.send(Data("GET / HTTP/1.1\r\n\r\n".utf8))
        let recordedRecord = macSide.takeOutput()

        // Replayed into fresh gateway sessions for the same control session and transport:
        // answered, never ready, whatever follows.
        let followUps: [(String, Data?)] = [
            ("nothing", nil),
            ("the recorded confirmation", recordedConfirmation),
            ("the recorded confirmation and record", recordedConfirmation + recordedRecord),
            ("the recorded record", recordedRecord),
            ("a forged record", framed(Data(repeating: 0x42, count: 48))),
            ("message 1 again", recordedFirst),
        ]
        for (label, followUp) in followUps {
            var replayed = try gateway()
            XCTAssertEqual(try replayed.receive(recordedFirst), [], label)
            XCTAssertFalse(replayed.takeOutput().isEmpty, "\(label): KK answers a replayed message 1")
            XCTAssertTrue(replayed.isAwaitingConfirmation, label)
            XCTAssertFalse(replayed.isEstablished, label)
            XCTAssertThrowsError(try replayed.send(Data([1])), "\(label): nothing is sent toward a replay")
            if let followUp {
                XCTAssertThrowsError(try replayed.receive(followUp), label)
                XCTAssertTrue(replayed.hasFailed, label)
            }
            XCTAssertFalse(replayed.isEstablished, label)
        }

        // A replay that only stalls ends at the owner's deadline.
        var stalled = try gateway()
        stalled.readyDeadline = 6
        XCTAssertEqual(try stalled.receive(recordedFirst, now: 0.1), [])
        XCTAssertThrowsError(try stalled.enforceDeadline(now: 6)) { XCTAssertEqual($0 as? DataLinkError, .readyTimedOut) }
        XCTAssertFalse(stalled.isEstablished)
    }

    // MARK: - Wrong confirmation

    func testConfirmationFromAnotherSessionTransportOrHandshakeFails() throws {
        // The confirmation a client sealed in another handshake: another control session,
        // another transport, another connection of the same session, or another paired Mac.
        func confirmation(from client: inout SecureStreamSession, armed: TransportKind, gatewayHash: Data,
                          clientKey: Data) throws -> Data {
            var peer = try SecureStreamSession(responder: phone, clientKey: clientKey, sessionHash: gatewayHash, armed: armed)
            _ = try peer.receive(client.takeOutput())
            _ = try client.receive(peer.takeOutput())
            return client.takeOutput()
        }
        var otherSession = try client(hash: otherSessionHash)
        var otherTransport = try client(.usb)
        var otherConnection = try client()
        var stranger = try SecureStreamSession(initiator: otherMac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                               transport: .peerWiFi)
        let foreign: [(String, Data)] = [
            ("another session", try confirmation(from: &otherSession, armed: .peerWiFi, gatewayHash: otherSessionHash,
                                                 clientKey: mac.publicKey)),
            ("another transport", try confirmation(from: &otherTransport, armed: .usb, gatewayHash: sessionHash,
                                                   clientKey: mac.publicKey)),
            ("another connection", try confirmation(from: &otherConnection, armed: .peerWiFi, gatewayHash: sessionHash,
                                                    clientKey: mac.publicKey)),
            ("another paired Mac", try confirmation(from: &stranger, armed: .peerWiFi, gatewayHash: sessionHash,
                                                    clientKey: otherMac.publicKey)),
        ]
        for (label, bytes) in foreign {
            var macSide = try client()
            var phoneSide = try gateway()
            _ = try handshake(&macSide, &phoneSide)
            XCTAssertThrowsError(try phoneSide.receive(bytes), label) { XCTAssertEqual($0 as? NoiseError, .decryptFailed, label) }
            XCTAssertFalse(phoneSide.isEstablished, label)
            XCTAssertTrue(phoneSide.hasFailed, label)
        }

        // The gateway's own traffic reflected back cannot stand in for the confirmation:
        // the gateway sends nothing before it is ready, and message 2 is not a record.
        var macSide = try client()
        var phoneSide = try gateway()
        XCTAssertEqual(try phoneSide.receive(macSide.takeOutput()), [])
        let reply = phoneSide.takeOutput()
        XCTAssertThrowsError(try phoneSide.receive(reply))
        XCTAssertFalse(phoneSide.isEstablished)
    }

    func testDataOrAnyOtherRecordBeforeTheConfirmationFails() throws {
        let candidates: [(String, Data)] = [
            ("application data", Data("GET / HTTP/1.1\r\n\r\n".utf8)),
            ("a resume record", try ResumeRecord.encode([StreamPosition(i: 1, r: 10, f: false)])),
            ("an empty record", Data()),
            ("a version 1 style label", Data("topspot-data-v1 key confirmation".utf8)),
            ("the confirmation with a trailing byte", DataLinkConfirmation.record + Data([0])),
            ("the confirmation cut short", Data(DataLinkConfirmation.record.dropLast())),
        ]
        for (label, plaintext) in candidates {
            // A client that skips the confirmation: the raw handshake plus the record codec.
            var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: sessionHash,
                                                    transport: .peerWiFi)
            var phoneSide = try gateway()
            XCTAssertEqual(try phoneSide.receive(framed(try initiator.start())), [], label)
            let link = try initiator.finish(unframed(phoneSide.takeOutput()))
            var codec = SealedRecordCodec(link: link)
            let sealed = try codec.encode(plaintext)
            let followedByConfirmation = sealed + (try codec.encode(DataLinkConfirmation.record))
            XCTAssertThrowsError(try phoneSide.receive(followedByConfirmation), label) {
                XCTAssertEqual($0 as? DataLinkError, .confirmationFailed, label)
            }
            XCTAssertFalse(phoneSide.isEstablished, label)
            XCTAssertThrowsError(try phoneSide.receive(Data()), "\(label): a failed session stays failed")
        }

        // The same codec path with the genuine confirmation first is accepted, so the
        // failures above are about content and order, not about the test's client.
        var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: sessionHash,
                                                transport: .peerWiFi)
        var phoneSide = try gateway()
        _ = try phoneSide.receive(framed(try initiator.start()))
        var codec = SealedRecordCodec(link: try initiator.finish(unframed(phoneSide.takeOutput())))
        let data = Data("hello".utf8)
        XCTAssertEqual(try phoneSide.receive(try codec.encode(DataLinkConfirmation.record) + (try codec.encode(data))), [data])
        XCTAssertTrue(phoneSide.isEstablished)
    }

    // MARK: - Coalesced reads

    func testRecordsInTheConfirmationReadAreDelivered() throws {
        let records = [Data("first".utf8), Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 * 13) }), Data("last".utf8)]
        for chunk in [Int.max, 1, 7, 1_000] {
            var macSide = try client(.usb)
            var phoneSide = try gateway(.usb)
            XCTAssertEqual(try phoneSide.receive(macSide.takeOutput()), [])
            XCTAssertEqual(try macSide.receive(phoneSide.takeOutput()), [])
            for record in records { try macSide.send(record) }
            let wire = macSide.takeOutput()
            var delivered = Data()
            var offset = wire.startIndex
            while offset < wire.endIndex {
                let end = wire.index(offset, offsetBy: min(chunk, wire.endIndex - offset))
                for record in try phoneSide.receive(Data(wire[offset..<end])) { delivered.append(record) }
                offset = end
            }
            XCTAssertTrue(phoneSide.isEstablished, "chunk \(chunk)")
            XCTAssertEqual(delivered, records.reduce(Data(), +), "chunk \(chunk)")
        }
    }

    // MARK: - Resume record (D11), both ends

    /// Two ends that behave like the apps around `SecureConnection`: each flushes after every
    /// read, reports ready once, and only then lets the app send. The iPhone, on ready,
    /// sends its stream positions first (D11); the Mac, which already has a mux, waits for
    /// them, answers with its own, then sends data. Bytes move in uneven pieces, and each
    /// direction may deliver several writes in one read.
    func testIPhoneFirstResumeRecordStillFlowsBetweenBothEnds() throws {
        for (chunk, macHasMux) in [(5, true), (64, true), (Int.max, true), (3, false), (Int.max, false)] {
            try runBothEnds(chunk: chunk, macHasMux: macHasMux)
        }
    }

    private final class End {
        var session: SecureStreamSession
        var announced = false
        var received: [Data] = []
        var wire = Data()
        /// Bytes written before this end reported ready.
        var writtenBeforeReady = Data()
        var onReady: (End) throws -> Void = { _ in }
        var onRecord: (End, Data) throws -> Void = { _, _ in }

        init(_ session: SecureStreamSession) {
            self.session = session
            flush()
        }

        func flush() {
            let bytes = session.takeOutput()
            if !announced { writtenBeforeReady.append(bytes) }
            wire.append(bytes)
        }

        func send(_ bytes: Data) throws {
            try session.send(bytes)
            flush()
        }

        func receive(_ bytes: Data) throws {
            let records = try session.receive(bytes)
            flush()
            if session.isEstablished, !announced {
                announced = true
                try onReady(self)
            }
            for record in records {
                received.append(record)
                try onRecord(self, record)
            }
        }
    }

    private func runBothEnds(chunk: Int, macHasMux: Bool) throws {
        let label = "chunk \(chunk), Mac has mux: \(macHasMux)"
        let phonePositions = [StreamPosition(i: 1, r: 4_096, f: false), StreamPosition(i: 3, r: 17, f: true)]
        let macPositions = [StreamPosition(i: 1, r: 1_000, f: false), StreamPosition(i: 3, r: 22, f: true)]
        let macData = Data("mux frames from the Mac".utf8)
        let phoneData = Data("mux frames from the iPhone".utf8)

        let macEnd = End(try client(.peerWiFi))
        let phoneEnd = End(try gateway(.peerWiFi))
        var macAwaitingResume = false
        var phoneAwaitingResume = false

        macEnd.onReady = { end in
            if macHasMux {
                macAwaitingResume = true // waits for the iPhone's positions
            } else {
                try end.send(macData) // a new mux may write at once
            }
        }
        macEnd.onRecord = { end, record in
            guard macAwaitingResume else { return }
            macAwaitingResume = false
            XCTAssertEqual(try ResumeRecord.decode(record), phonePositions, label)
            try end.send(try ResumeRecord.encode(macPositions))
            try end.send(macData)
        }
        phoneEnd.onReady = { end in
            if macHasMux {
                phoneAwaitingResume = true
                try end.send(try ResumeRecord.encode(phonePositions))
            }
        }
        phoneEnd.onRecord = { end, record in
            guard phoneAwaitingResume else { return }
            phoneAwaitingResume = false
            XCTAssertEqual(try ResumeRecord.decode(record), macPositions, label)
            try end.send(phoneData)
        }

        var moved = true
        var rounds = 0
        while moved {
            moved = false
            rounds += 1
            XCTAssertLessThan(rounds, 10_000, label)
            for (from, to) in [(macEnd, phoneEnd), (phoneEnd, macEnd)] where !from.wire.isEmpty {
                moved = true
                let piece = from.wire.prefix(chunk)
                from.wire = Data(from.wire.dropFirst(piece.count))
                try to.receive(Data(piece))
            }
        }

        XCTAssertTrue(macEnd.session.isEstablished && phoneEnd.session.isEstablished, label)
        XCTAssertFalse(macAwaitingResume || phoneAwaitingResume, label)
        // The iPhone wrote nothing but message 2 before it was ready.
        let early = [UInt8](phoneEnd.writtenBeforeReady)
        XCTAssertGreaterThan(early.count, 2, label)
        XCTAssertLessThanOrEqual(early.count, 2 + SecureStreamSession.maximumHandshakeMessage, label)
        if early.count > 2 {
            let declared = Int(early[0]) << 8 | Int(early[1])
            XCTAssertEqual(declared, early.count - 2, "\(label): one handshake frame and nothing else")
        }
        if macHasMux {
            XCTAssertEqual(macEnd.received.first, try ResumeRecord.encode(phonePositions), "\(label): the iPhone's record comes first")
            XCTAssertEqual(phoneEnd.received, [try ResumeRecord.encode(macPositions), macData], label)
            XCTAssertEqual(macEnd.received, [try ResumeRecord.encode(phonePositions), phoneData], label)
        } else {
            XCTAssertEqual(phoneEnd.received, [macData], label)
            XCTAssertEqual(macEnd.received, [], label)
        }
    }

    // MARK: - Deadline

    func testResponderTimesOutWithoutTheConfirmation() throws {
        var macSide = try client()
        var phoneSide = try gateway()
        phoneSide.readyDeadline = 5
        XCTAssertEqual(try phoneSide.receive(macSide.takeOutput(), now: 1), [])
        XCTAssertEqual(try macSide.receive(phoneSide.takeOutput()), [])
        let confirmation = macSide.takeOutput()
        XCTAssertNoThrow(try phoneSide.enforceDeadline(now: 4.99))
        XCTAssertThrowsError(try phoneSide.enforceDeadline(now: 5)) { XCTAssertEqual($0 as? DataLinkError, .readyTimedOut) }
        XCTAssertTrue(phoneSide.hasFailed)
        XCTAssertThrowsError(try phoneSide.receive(confirmation), "a late confirmation does not revive it") {
            XCTAssertEqual($0 as? DataLinkError, .wrongState)
        }
        XCTAssertFalse(phoneSide.isEstablished)

        // A confirmation that arrives after the deadline, before any timer ran, fails too.
        var lateMac = try client()
        var late = try gateway()
        late.readyDeadline = 5
        let lateConfirmation = try handshake(&lateMac, &late)
        XCTAssertThrowsError(try late.receive(lateConfirmation, now: 5.5)) {
            XCTAssertEqual($0 as? DataLinkError, .readyTimedOut)
        }
        XCTAssertFalse(late.isEstablished)

        // In time: ready, and the deadline no longer matters.
        var onTimeMac = try client()
        var onTime = try gateway()
        onTime.readyDeadline = 5
        let onTimeConfirmation = try handshake(&onTimeMac, &onTime)
        XCTAssertEqual(try onTime.receive(onTimeConfirmation, now: 4), [])
        XCTAssertTrue(onTime.isEstablished)
        XCTAssertNoThrow(try onTime.enforceDeadline(now: 1_000))
        try onTimeMac.send(Data("after".utf8))
        XCTAssertEqual(try onTime.receive(onTimeMac.takeOutput(), now: 1_000), [Data("after".utf8)])

        // No deadline: no bound.
        var unboundedMac = try client()
        var unbounded = try gateway()
        XCTAssertEqual(try unbounded.receive(unboundedMac.takeOutput(), now: 0), [])
        XCTAssertNoThrow(try unbounded.enforceDeadline(now: .greatestFiniteMagnitude))
        XCTAssertFalse(unbounded.hasFailed)
    }

    func testInitiatorTimesOutWithoutTheReply() throws {
        var macSide = try client()
        macSide.readyDeadline = 3
        _ = macSide.takeOutput()
        XCTAssertNoThrow(try macSide.enforceDeadline(now: 2))
        XCTAssertThrowsError(try macSide.enforceDeadline(now: 3)) { XCTAssertEqual($0 as? DataLinkError, .readyTimedOut) }
        XCTAssertFalse(macSide.isEstablished)
        XCTAssertThrowsError(try macSide.send(Data([1])))
    }
}
