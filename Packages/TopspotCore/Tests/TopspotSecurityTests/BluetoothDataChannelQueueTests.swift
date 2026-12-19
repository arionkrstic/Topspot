import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

// `BluetoothDataChannel`'s backlog as a moving-head queue (EFFICIENCY.md, "Data copy forms,
// follow-ups"): long backlogs drained in many small steps, sends that land behind a partly
// drained backlog, and a close or an overflow from inside `write` deep into a long drain. The
// behaviour pinned is the one `BluetoothDataChannelTests` pins for short backlogs: order, the
// byte count, the bound, and that the first failure or close ends writing at once.

/// The radio under one end: takes chunks while it has room and keeps what it took.
private final class QueueTestRadio {
    var room = Int.max
    private(set) var taken: [Data] = []
    private var unread = Data()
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
}

private struct QueueTestPair {
    let client: BluetoothDataChannel
    let clientRadio: QueueTestRadio
    let gateway: BluetoothDataChannel
    let gatewayRadio: QueueTestRadio
}

final class BluetoothDataChannelQueueTests: XCTestCase {
    private let mac = DeviceIdentity()
    private let phone = DeviceIdentity()
    private let sessionHash = Data(repeating: 0x5A, count: 32)

    /// A record's bytes on the wire beyond its plaintext: the 2-byte length and the 16-byte tag.
    private let queueOverhead = 18
    /// Plaintext that seals to exactly 64 bytes, so 16384 of them fill the bound exactly.
    private let smallPlaintext = 64 - 18

    private func queuePair() throws -> QueueTestPair {
        let clientRadio = QueueTestRadio(), gatewayRadio = QueueTestRadio()
        let gatewaySession = try streamGateway(phone, from: mac, session: sessionHash, armed: .bluetooth)
        let clientSession = try streamClient(mac, to: phone, session: sessionHash, .bluetooth)
        let pair = QueueTestPair(client: BluetoothDataChannel(session: clientSession, write: clientRadio.write),
                                 clientRadio: clientRadio,
                                 gateway: BluetoothDataChannel(session: gatewaySession, write: gatewayRadio.write),
                                 gatewayRadio: gatewayRadio)
        pair.client.drain()
        pair.gateway.drain()
        _ = try queuePump(pair)
        XCTAssertTrue(pair.client.isEstablished && pair.gateway.isEstablished)
        return pair
    }

    /// Moves what each radio took to the other end, in reads of `piece` bytes, until both are
    /// quiet; returns the records the gateway read.
    private func queuePump(_ pair: QueueTestPair, piece: Int = 4_096) throws -> [Data] {
        var atGateway: [Data] = []
        while true {
            let up = pair.clientRadio.takeUnread(), down = pair.gatewayRadio.takeUnread()
            if up.isEmpty && down.isEmpty { break }
            var offset = up.startIndex
            while offset < up.endIndex {
                let end = min(offset + piece, up.endIndex)
                atGateway += try pair.gateway.receive(Data(up[offset..<end])).records
                offset = end
            }
            offset = down.startIndex
            while offset < down.endIndex {
                let end = min(offset + piece, down.endIndex)
                _ = try pair.client.receive(Data(down[offset..<end]))
                offset = end
            }
        }
        return atGateway
    }

    /// A distinct plaintext of `count` bytes (at least 4) for message `index`.
    private func queueMessage(_ index: Int, count: Int) -> Data {
        var data = Data(count: count)
        data[0] = UInt8(truncatingIfNeeded: index >> 24)
        data[1] = UInt8(truncatingIfNeeded: index >> 16)
        data[2] = UInt8(truncatingIfNeeded: index >> 8)
        data[3] = UInt8(truncatingIfNeeded: index)
        for i in 4..<count { data[i] = UInt8(truncatingIfNeeded: index &* 31 &+ i) }
        return data
    }

    func testLongBacklogDrainsInManyStepsInOrder() throws {
        let pair = try queuePair()
        pair.clientRadio.room = 0
        var sent: [Data] = []
        var waiting: [Int] = []  // sealed sizes still in the backlog, oldest first
        var waitingHead = 0
        func send(_ count: Int) throws {
            let message = queueMessage(sent.count, count: count)
            try pair.client.send(message)
            sent.append(message)
            waiting.append(count + queueOverhead)
        }
        for i in 0..<3_000 { try send(4 + (i &* 37) % 300) }
        XCTAssertEqual(pair.client.backlogBytes, waiting.reduce(0, +))

        let steps = [1, 2, 3, 5, 8, 13, 31, 32, 33, 64, 100, 1_000]
        var round = 0
        while waitingHead < waiting.count {
            let step = steps[round % steps.count]
            let before = pair.clientRadio.taken.count
            pair.clientRadio.room = step
            pair.client.drain()
            let moved = min(step, waiting.count - waitingHead)
            XCTAssertEqual(pair.clientRadio.taken.count - before, moved, "round \(round)")
            XCTAssertEqual(pair.clientRadio.taken.suffix(moved).map(\.count), Array(waiting[waitingHead..<(waitingHead + moved)]))
            waitingHead += moved
            XCTAssertEqual(pair.client.backlogBytes, waiting[waitingHead...].reduce(0, +), "round \(round)")
            // New sends while chunks wait go behind them.
            pair.clientRadio.room = 0
            if round % 7 == 3 { for k in 0..<3 { try send(10 + k) } }
            round += 1
        }
        XCTAssertEqual(pair.client.backlogBytes, 0)

        // Emptied, the queue takes and writes a new chunk at once.
        pair.clientRadio.room = .max
        let before = pair.clientRadio.taken.count
        try send(20)
        XCTAssertEqual(pair.clientRadio.taken.count, before + 1)
        XCTAssertEqual(pair.client.backlogBytes, 0)

        XCTAssertEqual(try queuePump(pair), sent)
        XCTAssertTrue(pair.client.isEstablished && pair.gateway.isEstablished)
    }

    func testFullBacklogOfSmallChunksDrainsOneAtATime() throws {
        let pair = try queuePair()
        pair.clientRadio.room = 0
        var sent: [Data] = []
        let fill = BluetoothDataChannel.backlogLimit / 64
        for i in 0..<fill {
            let message = queueMessage(i, count: smallPlaintext)
            try pair.client.send(message)
            sent.append(message)
        }
        XCTAssertEqual(pair.client.backlogBytes, BluetoothDataChannel.backlogLimit)

        // One chunk per drain, as the radio's space callback gives room one write at a time.
        let taken = pair.clientRadio.taken.count
        for k in 1...10_000 {
            pair.clientRadio.room = 1
            pair.client.drain()
            if pair.client.backlogBytes != BluetoothDataChannel.backlogLimit - k * 64 {
                XCTFail("after \(k) single drains the backlog is \(pair.client.backlogBytes)")
                break
            }
        }
        XCTAssertEqual(pair.clientRadio.taken.count, taken + 10_000)

        // Refill to the bound exactly behind what still waits; it holds.
        pair.clientRadio.room = 0
        for i in fill..<(fill + 10_000) {
            let message = queueMessage(i, count: smallPlaintext)
            try pair.client.send(message)
            sent.append(message)
        }
        XCTAssertEqual(pair.client.backlogBytes, BluetoothDataChannel.backlogLimit)
        XCTAssertTrue(pair.client.isOpen)

        pair.clientRadio.room = .max
        pair.client.drain()
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertEqual(pair.clientRadio.taken.count, taken + fill + 10_000)
        XCTAssertEqual(try queuePump(pair, piece: 65_536), sent)
    }

    func testOverflowFromInsideWriteDeepInADrainStopsIt() throws {
        let pair = try queuePair()
        pair.clientRadio.room = 0
        let fill = BluetoothDataChannel.backlogLimit / 64
        for i in 0..<fill { try pair.client.send(queueMessage(i, count: smallPlaintext)) }
        let before = pair.clientRadio.taken.count
        var writes = 0
        var thrown: Error?
        // Past 8192 taken, so the queue has been cut once before the failure.
        let at = 9_000
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in
            writes += 1
            guard writes == at else { return }
            // At write `at`, `at - 1` chunks of 64 bytes have left the backlog; this seals to more.
            do { try client.send(Data(count: (at - 1) * 64)) } catch { thrown = error }
        }
        pair.clientRadio.room = .max
        pair.client.drain()
        pair.clientRadio.onWrite = nil

        XCTAssertEqual(thrown as? BluetoothDataChannel.Failure, .backlogOverflow)
        XCTAssertEqual(pair.clientRadio.taken.count, before + at, "the drain stops at the failure")
        XCTAssertEqual(pair.client.failure, .backlogOverflow)
        XCTAssertEqual(pair.client.backlogBytes, 0, "the backlog is dropped with the path")
        XCTAssertFalse(pair.client.isOpen)
        // Reported once; nothing more is written.
        pair.client.drain()
        XCTAssertNoThrow(try pair.client.send(Data([1])))
        XCTAssertEqual(pair.clientRadio.taken.count, before + at)
    }

    func testSendThatFillsTheBoundFromInsideWriteGoesLast() throws {
        let pair = try queuePair()
        pair.clientRadio.room = 0
        var sent: [Data] = []
        let fill = BluetoothDataChannel.backlogLimit / 64
        for i in 0..<fill {
            let message = queueMessage(i, count: smallPlaintext)
            try pair.client.send(message)
            sent.append(message)
        }
        var writes = 0
        // At write `at`, `at - 1` chunks of 64 bytes have left; one record of that size fills
        // the bound exactly (it stays below the largest record plaintext).
        let at = 1_000
        let extra = queueMessage(fill, count: (at - 1) * 64 - queueOverhead)
        XCTAssertLessThanOrEqual(extra.count, SealedRecordCodec.maximumPlaintext)
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in
            writes += 1
            guard writes == at else { return }
            // Explicit do/catch: `try` inside XCTAssertNoThrow made this closure infer as throwing.
            do { try client.send(extra) } catch { XCTFail("send inside write threw \(error)") }
            XCTAssertEqual(client.backlogBytes, BluetoothDataChannel.backlogLimit)
        }
        pair.clientRadio.room = .max
        pair.client.drain()
        pair.clientRadio.onWrite = nil
        XCTAssertTrue(pair.client.isOpen)
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertEqual(writes, fill + 1, "every chunk offered once, the late one last")
        XCTAssertEqual(try queuePump(pair, piece: 65_536), sent + [extra])
    }

    func testCloseFromInsideWriteDeepInADrainStopsIt() throws {
        let pair = try queuePair()
        pair.clientRadio.room = 0
        for i in 0..<5_000 { try pair.client.send(queueMessage(i, count: 4 + i % 50)) }
        // Drain part of it first; the second drain passes 2500 taken, where the queue is cut,
        // before the close.
        pair.clientRadio.room = 1_234
        pair.client.drain()
        let before = pair.clientRadio.taken.count
        var writes = 0
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in
            writes += 1
            if writes == 2_500 { client.close() }
        }
        pair.clientRadio.room = .max
        pair.client.drain()
        pair.clientRadio.onWrite = nil
        XCTAssertEqual(pair.clientRadio.taken.count, before + 2_500, "the drain stops at the close")
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertFalse(pair.client.isOpen || pair.client.hasFailed)
        XCTAssertNil(pair.client.failure)
        pair.client.drain()
        XCTAssertNoThrow(try pair.client.send(Data([1])))
        XCTAssertEqual(pair.clientRadio.taken.count, before + 2_500, "nothing is written after close")
    }
}
