import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

/// The radio under one end: takes chunks while it has room and keeps what it took.
private final class BLEChannelTestRadio {
    /// Chunks it will still take; `drain` stops at the first refusal.
    var room = Int.max
    /// Every chunk taken, in order.
    private(set) var taken: [Data] = []
    /// Taken bytes not yet delivered to the peer.
    private var unread = Data()
    /// Runs inside `write`, after the chunk is taken (re-entrancy tests).
    var onWrite: ((Data) -> Void)?

    func write(_ chunk: Data) -> Bool {
        guard room > 0 else { return false }
        room -= 1
        taken.append(chunk)
        unread.append(chunk)
        onWrite?(chunk)
        return true
    }

    func takeUnread() -> Data {
        defer { unread = Data() }
        return unread
    }

    var takenBytes: Int { taken.reduce(0) { $0 + $1.count } }
}

private struct BLEChannelTestPair {
    let client: BluetoothDataChannel
    let clientRadio: BLEChannelTestRadio
    let gateway: BluetoothDataChannel
    let gatewayRadio: BLEChannelTestRadio
}

/// `BluetoothDataChannel`: the BLE data session and sealed backlog both apps share
/// (docs/BLE-DATA-CHANNEL.md). Plain `import`, so only the public API the apps use is tested.
final class BluetoothDataChannelTests: XCTestCase {
    private let mac = DeviceIdentity()
    private let phone = DeviceIdentity()
    private let sessionHash = Data(repeating: 0x3C, count: 32)

    /// A record's bytes on the wire beyond its plaintext: the 2-byte length and the 16-byte tag.
    private let recordOverhead = 18

    private func makeChannelPair(gatewayDeadline: TimeInterval? = nil) throws -> BLEChannelTestPair {
        let clientRadio = BLEChannelTestRadio(), gatewayRadio = BLEChannelTestRadio()
        var gatewaySession = try streamGateway(phone, from: mac, session: sessionHash, armed: .bluetooth)
        gatewaySession.readyDeadline = gatewayDeadline
        let clientSession = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        let client = BluetoothDataChannel(session: clientSession, write: clientRadio.write)
        let gateway = BluetoothDataChannel(session: gatewaySession, write: gatewayRadio.write)
        client.drain()  // as the app does once the channel is stored
        gateway.drain()
        return BLEChannelTestPair(client: client, clientRadio: clientRadio, gateway: gateway, gatewayRadio: gatewayRadio)
    }

    /// Feeds `bytes` to `channel` in reads of `piece` bytes; returns the records and how many
    /// reads reported the session becoming ready.
    private func feedChannel(_ channel: BluetoothDataChannel, _ bytes: Data, piece: Int,
                             now: TimeInterval? = nil) throws -> (records: [Data], readyEvents: Int) {
        var records: [Data] = [], ready = 0
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = min(offset + piece, bytes.endIndex)
            let inbound = try channel.receive(Data(bytes[offset..<end]), now: now)
            records += inbound.records
            if inbound.becameEstablished { ready += 1 }
            offset = end
        }
        return (records, ready)
    }

    /// Moves what each radio took to the other end until both are quiet.
    @discardableResult
    private func pumpChannels(_ pair: BLEChannelTestPair, piece: Int = 7)
        throws -> (atClient: [Data], atGateway: [Data], clientReady: Int, gatewayReady: Int) {
        var atClient: [Data] = [], atGateway: [Data] = [], clientReady = 0, gatewayReady = 0
        while true {
            let up = pair.clientRadio.takeUnread(), down = pair.gatewayRadio.takeUnread()
            if up.isEmpty && down.isEmpty { break }
            let g = try feedChannel(pair.gateway, up, piece: piece)
            atGateway += g.records; gatewayReady += g.readyEvents
            let c = try feedChannel(pair.client, down, piece: piece)
            atClient += c.records; clientReady += c.readyEvents
        }
        return (atClient, atGateway, clientReady, gatewayReady)
    }

    private func establishedPair() throws -> BLEChannelTestPair {
        let pair = try makeChannelPair()
        let result = try pumpChannels(pair)
        XCTAssertEqual(result.clientReady, 1)
        XCTAssertEqual(result.gatewayReady, 1)
        XCTAssertTrue(pair.client.isEstablished && pair.gateway.isEstablished)
        return pair
    }

    private func message(_ side: String, _ index: Int) -> Data { Data("\(side) message \(index)".utf8) }

    // MARK: Many messages in a row (the 8311279 repeat bug)

    func testManyMessagesInARowBothWays() throws {
        let pair = try establishedPair()
        let clientBefore = pair.clientRadio.takenBytes, gatewayBefore = pair.gatewayRadio.takenBytes
        var up: [Data] = [], down: [Data] = []
        var atClient: [Data] = [], atGateway: [Data] = []
        for round in 0..<40 {
            // Several sends in a row before any read, then a read in uneven pieces.
            for k in 0..<(round % 5 + 1) {
                let u = message("up", up.count), d = message("down", down.count)
                try pair.client.send(u); up.append(u)
                if k % 2 == 0 { try pair.gateway.send(d); down.append(d) }
            }
            let moved = try pumpChannels(pair, piece: [1, 7, 64, 1_000][round % 4])
            atClient += moved.atClient; atGateway += moved.atGateway
            XCTAssertEqual(moved.clientReady + moved.gatewayReady, 0, "ready is reported once")
        }
        XCTAssertEqual(atGateway, up)
        XCTAssertEqual(atClient, down)
        // Each record went to the radio exactly once: a repeated record would also be refused
        // as a replay by the peer above, but this pins the byte count.
        XCTAssertEqual(pair.clientRadio.takenBytes - clientBefore, up.reduce(0) { $0 + $1.count + recordOverhead })
        XCTAssertEqual(pair.gatewayRadio.takenBytes - gatewayBefore, down.reduce(0) { $0 + $1.count + recordOverhead })
    }

    func testEachSendWritesOnlyItsOwnRecord() throws {
        let pair = try establishedPair()
        let before = pair.clientRadio.taken.count
        let a = Data(repeating: 0xA1, count: 300), b = Data(repeating: 0xB2, count: 5)
        try pair.client.send(a)
        try pair.client.send(b)
        let written = Array(pair.clientRadio.taken.dropFirst(before))
        // With the bug, the second write held a's record again ahead of b's.
        XCTAssertEqual(written.map(\.count), [a.count + recordOverhead, b.count + recordOverhead])
        pair.client.drain()
        XCTAssertEqual(pair.clientRadio.taken.count, before + 2, "a drain with nothing waiting writes nothing")
        XCTAssertEqual(try pumpChannels(pair).atGateway, [a, b])
    }

    func testLargeSendSpansRecordsAndArrivesWhole() throws {
        let pair = try establishedPair()
        let upload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try pair.client.send(upload)
        let atGateway = try pumpChannels(pair, piece: 4_096).atGateway
        XCTAssertGreaterThan(atGateway.count, 1, "split into records at the Noise limit")
        XCTAssertEqual(atGateway.reduce(Data(), +), upload)
    }

    // MARK: Order: output queued before records are returned

    func testMessageOneWaitsForTheFirstDrain() throws {
        let radio = BLEChannelTestRadio()
        let first = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        let second = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        let client = BluetoothDataChannel(session: first, write: radio.write)
        XCTAssertTrue(radio.taken.isEmpty, "nothing is written before the app has stored the channel")
        XCTAssertGreaterThan(client.backlogBytes, 0)
        let closed = BluetoothDataChannel(session: second, write: radio.write)
        closed.close()
        closed.drain()
        XCTAssertTrue(radio.taken.isEmpty, "a channel closed before its first drain writes nothing")
        client.drain()
        XCTAssertEqual(radio.taken.count, 1)
        XCTAssertEqual(client.backlogBytes, 0)
    }

    func testHandshakeReplyIsQueuedBeforeReceiveReturns() throws {
        let pair = try makeChannelPair()
        XCTAssertEqual(pair.clientRadio.taken.count, 1, "message 1 went out on the first drain")
        pair.gatewayRadio.room = 0
        let inbound = try pair.gateway.receive(pair.clientRadio.takeUnread())
        XCTAssertEqual(inbound, .init(records: [], becameEstablished: false))
        XCTAssertGreaterThan(pair.gateway.backlogBytes, 0, "the reply waits in the backlog")
        XCTAssertFalse(pair.gateway.isEstablished, "message 1 alone does not make the gateway ready")
        pair.gatewayRadio.room = .max
        pair.gateway.drain()
        XCTAssertEqual(pair.gateway.backlogBytes, 0)
        XCTAssertEqual(try pumpChannels(pair).gatewayReady, 1)
    }

    func testConfirmationIsWrittenBeforeRecordsOfTheSameReadAreReturned() throws {
        // The gateway can send only once confirmed, so the client sees the reply alone. To get a
        // reply and a record in one read, a copy of the client's session (same keys) confirms the
        // gateway first, as in SecureStreamSessionTests.
        var clientSession = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        var gatewaySession = try streamGateway(phone, from: mac, session: sessionHash, armed: .bluetooth)
        _ = try gatewaySession.receive(clientSession.takeOutput())
        let reply = gatewaySession.takeOutput()
        var copy = clientSession
        _ = try copy.receive(reply)
        let confirmation = copy.takeOutput()
        _ = try gatewaySession.receive(confirmation)
        try gatewaySession.send(Data("first".utf8))

        let radio = BLEChannelTestRadio()
        var answered: [Data] = []
        let client = BluetoothDataChannel(session: clientSession, write: radio.write)
        XCTAssertTrue(radio.taken.isEmpty, "message 1 was already taken")
        let inbound = try client.receive(reply + gatewaySession.takeOutput())
        // When the records come back, the confirmation is already on the radio.
        XCTAssertEqual(radio.taken, [confirmation])
        XCTAssertEqual(inbound, .init(records: [Data("first".utf8)], becameEstablished: true))
        for _ in inbound.records { try client.send(Data("answer".utf8)); answered = radio.taken }
        XCTAssertEqual(answered.first, confirmation, "an answer to a record follows the confirmation")
        XCTAssertEqual(answered.count, 2)
    }

    // MARK: Backlog

    func testBacklogWaitsInOrderAndDrainsAsRoomComes() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        let sent = (0..<10).map { message("queued", $0) }
        for m in sent { try pair.client.send(m) }
        XCTAssertEqual(pair.client.backlogBytes, sent.reduce(0) { $0 + $1.count + recordOverhead })
        pair.clientRadio.room = 3
        pair.client.drain()
        XCTAssertEqual(pair.client.backlogBytes, sent.dropFirst(3).reduce(0) { $0 + $1.count + recordOverhead })
        // A new send while the radio is full goes behind the waiting chunks.
        let late = message("late", 0)
        try pair.client.send(late)
        pair.clientRadio.room = .max
        pair.client.drain()
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertEqual(try pumpChannels(pair).atGateway, sent + [late])
    }

    func testBacklogAtTheLimitHoldsAndOneByteMoreFails() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        // 16 one-record sends of exactly 64 KiB sealed fill the bound exactly.
        let plaintext = 65_536 - recordOverhead
        XCTAssertLessThanOrEqual(plaintext, SealedRecordCodec.maximumPlaintext)
        for _ in 0..<16 { try pair.client.send(Data(repeating: 7, count: plaintext)) }
        XCTAssertEqual(pair.client.backlogBytes, BluetoothDataChannel.backlogLimit)
        XCTAssertTrue(pair.client.isEstablished, "at the bound is still within it, as SealedBacklog")

        XCTAssertThrowsError(try pair.client.send(Data([1]))) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .backlogOverflow)
        }
        XCTAssertEqual(pair.client.backlogBytes, 0, "the backlog is dropped with the path")
        XCTAssertEqual(pair.client.failure, .backlogOverflow)
        XCTAssertTrue(pair.client.hasFailed)
        XCTAssertFalse(pair.client.isEstablished || pair.client.isOpen)
        // Reported once: later calls do nothing, throw nothing and write nothing.
        pair.clientRadio.room = .max
        let written = pair.clientRadio.taken.count
        XCTAssertNoThrow(try pair.client.send(Data([2])))
        pair.client.drain()
        XCTAssertEqual(pair.clientRadio.taken.count, written)
    }

    func testOneOversizeSendOverflowsAtOnce() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        XCTAssertThrowsError(try pair.client.send(Data(count: BluetoothDataChannel.backlogLimit))) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .backlogOverflow)
        }
        XCTAssertEqual(pair.client.backlogBytes, 0)
    }

    // MARK: Failure latching

    func testTamperedRecordFailsOnceAndLatches() throws {
        let pair = try establishedPair()
        try pair.gateway.send(Data("hello".utf8))
        var wire = pair.gatewayRadio.takeUnread()
        wire[wire.endIndex - 1] ^= 0x01
        pair.clientRadio.room = 0
        try pair.client.send(Data("waiting".utf8))
        XCTAssertGreaterThan(pair.client.backlogBytes, 0)

        XCTAssertThrowsError(try pair.client.receive(wire)) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .session)
        }
        XCTAssertEqual(pair.client.failure, .session)
        XCTAssertEqual(pair.client.backlogBytes, 0, "a failed channel writes nothing more")
        XCTAssertFalse(pair.client.isEstablished)
        pair.clientRadio.room = .max
        pair.client.drain()
        try pair.gateway.send(Data("valid".utf8))
        XCTAssertEqual(try pair.client.receive(pair.gatewayRadio.takeUnread()), .init(records: [], becameEstablished: false))
        XCTAssertNoThrow(try pair.client.send(Data("after".utf8)))
        XCTAssertTrue(pair.clientRadio.takeUnread().isEmpty)
        XCTAssertEqual(pair.client.failure, .session, "the first failure stays")
    }

    func testGatewaySendBeforeConfirmationFails() throws {
        let pair = try makeChannelPair()
        _ = try pair.gateway.receive(pair.clientRadio.takeUnread())
        XCTAssertThrowsError(try pair.gateway.send(Data("early".utf8))) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .session)
        }
        XCTAssertTrue(pair.gateway.hasFailed)
    }

    func testGatewayMissesItsReadyDeadline() throws {
        let pair = try makeChannelPair(gatewayDeadline: 10)
        let first = pair.clientRadio.takeUnread()
        let half = first.count / 2
        XCTAssertEqual(try pair.gateway.receive(Data(first.prefix(half)), now: 9).records, [])
        XCTAssertThrowsError(try pair.gateway.receive(Data(first.dropFirst(half)), now: 10)) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .session)
        }
        XCTAssertTrue(pair.gatewayRadio.taken.isEmpty, "no reply once the deadline passed")
        XCTAssertEqual(pair.gateway.failure, .session)
    }

    func testDeadlineIsIgnoredOnceReady() throws {
        let pair = try makeChannelPair(gatewayDeadline: 10)
        while true {
            let up = pair.clientRadio.takeUnread(), down = pair.gatewayRadio.takeUnread()
            if up.isEmpty && down.isEmpty { break }
            _ = try feedChannel(pair.gateway, up, piece: 7, now: 5)
            _ = try feedChannel(pair.client, down, piece: 7)
        }
        XCTAssertTrue(pair.gateway.isEstablished)
        try pair.client.send(Data("late".utf8))
        XCTAssertEqual(try feedChannel(pair.gateway, pair.clientRadio.takeUnread(), piece: 3, now: 99).records,
                       [Data("late".utf8)])
    }

    func testWrongSessionHashFailsTheHandshake() throws {
        let radio = BLEChannelTestRadio()
        let armed = try streamGateway(phone, from: mac, session: sessionHash, armed: .bluetooth)
        let gateway = BluetoothDataChannel(session: armed, write: radio.write)
        var stale = try streamClient(mac, to: phone, session: Data(repeating: 1, count: 32), .bluetooth)
        XCTAssertThrowsError(try gateway.receive(stale.takeOutput()))
        XCTAssertTrue(gateway.hasFailed)
        XCTAssertTrue(radio.taken.isEmpty)
    }

    // MARK: Close and re-entrancy

    func testCloseDropsBacklogAndEndsQuietly() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        try pair.client.send(Data("queued".utf8))
        pair.client.close()
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertFalse(pair.client.isOpen || pair.client.isEstablished || pair.client.hasFailed)
        XCTAssertNil(pair.client.failure, "a close is not a failure")
        pair.clientRadio.room = .max
        pair.client.drain()
        XCTAssertNoThrow(try pair.client.send(Data("after".utf8)))
        try pair.gateway.send(Data("to a closed end".utf8))
        XCTAssertEqual(try pair.client.receive(pair.gatewayRadio.takeUnread()).records, [])
        XCTAssertTrue(pair.clientRadio.takeUnread().isEmpty, "nothing is written after close")
        pair.client.close()
        XCTAssertNil(pair.client.failure)
    }

    func testCloseInsideWriteStopsTheDrain() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        for i in 0..<5 { try pair.client.send(message("queued", i)) }
        let before = pair.clientRadio.taken.count
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in client.close() }
        pair.clientRadio.room = .max
        pair.client.drain()
        XCTAssertEqual(pair.clientRadio.taken.count, before + 1, "the drain stops at the close")
        XCTAssertEqual(pair.client.backlogBytes, 0)
    }

    func testAWriteThatClosesTheChannelDropsTheRead() throws {
        // Reply and a record in one read, as in the test above; writing the confirmation closes
        // the channel (a flow failure the pump reports), so the read reports nothing.
        var clientSession = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        var gatewaySession = try streamGateway(phone, from: mac, session: sessionHash, armed: .bluetooth)
        _ = try gatewaySession.receive(clientSession.takeOutput())
        let reply = gatewaySession.takeOutput()
        var copy = clientSession
        _ = try copy.receive(reply)
        _ = try gatewaySession.receive(copy.takeOutput())
        try gatewaySession.send(Data("first".utf8))

        let radio = BLEChannelTestRadio()
        let client = BluetoothDataChannel(session: clientSession, write: radio.write)
        radio.onWrite = { [unowned client] _ in client.close() }
        let inbound = try client.receive(reply + gatewaySession.takeOutput())
        XCTAssertEqual(inbound, .init(records: [], becameEstablished: false))
        XCTAssertEqual(radio.taken.count, 1)
        XCTAssertFalse(client.isOpen || client.hasFailed)
    }

    func testSendFromInsideWriteNeverOffersAChunkTwice() throws {
        let pair = try establishedPair()
        pair.clientRadio.room = 0
        let first = (0..<3).map { message("first", $0) }
        for m in first { try pair.client.send(m) }
        var answers: [Data] = []
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in
            guard answers.count < 3 else { return }
            let answer = self.message("answer", answers.count)
            answers.append(answer)
            try? client.send(answer)
        }
        pair.clientRadio.room = .max
        pair.client.drain()
        pair.clientRadio.onWrite = nil
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertEqual(try pumpChannels(pair).atGateway, first + answers)
    }
}
