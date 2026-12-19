import Crypto
import Foundation
import TopspotCore
import TopspotSecurity
import XCTest

/// Small reads on the stream receive path (P2.1 fourth pass, docs/EFFICIENCY.md "Data path"):
/// a record arriving in TCP-segment-sized pieces is held in scratch storage that keeps its size
/// across records, and `SecureStreamSession` decodes in place. Read by read, the codec must give
/// exactly what a plain reference reader gives (the same records, the same error at the same read,
/// the same bytes held), whatever was left in the scratch storage by earlier records, and copies of
/// a codec or session holding a partial record must stay independent.
final class SmallReadTests: XCTestCase {
    /// Large, small and empty records in 1447-, 1448- and 1449-byte reads, reads that start with
    /// empty ones, and seeded random splits, compared with the reference after every read.
    func testTCPSizedReadsMatchTheReferenceAtEveryRead() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0x65, session: 0x2D)
        let stream = try smallReadStream([65_519, 17, 65_519, 1_430, 0, 4_096, 65_519, 1, 3_000, 65_518, 100],
                                         link: client)
        var schedules: [SmallReadSchedule] = [[1_447], [1_448], [1_449], [0, 1_448], [1, 1_448, 2]]
            .map { SmallReadSchedule($0) }
        schedules += ([21, 22, 23, 24] as [UInt64]).map { SmallReadSchedule(seed: $0) }
        for var schedule in schedules {
            let label = schedule.description
            var codec = SealedRecordCodec(link: gateway)
            var reference = ReferenceReader(link: gateway, bound: codec.maximumBuffered)
            let run = smallReadFeed(stream.wire, &codec, &reference, &schedule, label)
            XCTAssertNil(run.error, label)
            XCTAssertEqual(run.delivered, stream.plaintexts, label)
            XCTAssertEqual(codec.bufferedBytes, 0, label)
            XCTAssertLessThan(run.mostHeld, 65_537, "\(label): less than one whole record is ever held")
        }
    }

    /// Every record split, with records smaller and larger than the one before, so the scratch
    /// storage is grown, reused and left holding stale bytes of a longer record behind a shorter
    /// one. A record opened from more than its own bytes would fail its tag.
    func testScratchStorageReusedAcrossRecordsOfMixedSizes() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0x65, session: 0x2D)
        let sizes = [3, 65_519, 50, 65_519, 0, 20_000, 65_518, 16, 1_431, 65_519, 1]
        let stream = try smallReadStream(sizes, link: client)
        // 1: every length split across reads; 7 and 1448: every record but the empty ones split;
        // then empty, 1-, 2- and 1448-byte reads in turn.
        for var schedule in [[1], [7], [1_448], [0, 1, 2, 1_448]].map({ SmallReadSchedule($0) }) {
            let label = schedule.description
            var codec = SealedRecordCodec(link: gateway)
            var reference = ReferenceReader(link: gateway, bound: codec.maximumBuffered)
            let run = smallReadFeed(stream.wire, &codec, &reference, &schedule, label)
            XCTAssertNil(run.error, label)
            XCTAssertEqual(run.delivered, stream.plaintexts, label)
            XCTAssertEqual(codec.bufferedBytes, 0, label)
        }

        // The same after the scratch holds a whole largest record's bytes: the stream again, from
        // a codec that has already read it (counters continue), with each record cut one byte
        // short and then completed, so each opens from storage last filled by a longer record.
        var codec = SealedRecordCodec(link: gateway)
        var reference = ReferenceReader(link: gateway, bound: codec.maximumBuffered)
        var whole = SmallReadSchedule([65_537])
        _ = smallReadFeed(stream.wire, &codec, &reference, &whole, "warm-up")
        let again = try smallReadStream(sizes, link: client, after: sizes.count)
        for record in again.starts.indices {
            let start = again.starts[record], end = again.end(of: record)
            for (part, cut) in [("head", start..<(end - 1)), ("last byte", (end - 1)..<end)] {
                var one = SmallReadSchedule([cut.count])
                let run = smallReadFeed(again.wire[cut], &codec, &reference, &one, "record \(record), \(part)")
                XCTAssertNil(run.error, "record \(record), \(part)")
                XCTAssertEqual(run.delivered, part == "head" ? [Data]() : [again.plaintexts[record]],
                               "record \(record), \(part)")
            }
        }
        XCTAssertEqual(codec.bufferedBytes, 0)
    }

    /// The benchmark's shapes through `SecureStreamSession`: 64 KiB sends (two records, 65519 and
    /// 17 bytes) read back in 1448-byte pieces, and 256 KiB sends in 16384-byte pieces. A read
    /// returns exactly the records whose last byte it carries and nothing from an earlier read:
    /// 45 empty results and then both records, every round.
    func testSessionReadsReturnOnlyTheRecordsTheyComplete() throws {
        let mac = DeviceIdentity(privateKey: repeatedKey(0x71)), phone = DeviceIdentity(privateKey: repeatedKey(0x72))
        let session = Data(repeating: 0x4D, count: 32)
        var client = try streamClient(mac, to: phone, session: session, .usb)
        var gateway = try streamGateway(phone, from: mac, session: session, armed: .usb)
        _ = try gateway.receive(client.takeOutput())
        _ = try client.receive(gateway.takeOutput())
        _ = try gateway.receive(client.takeOutput())
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)

        for (size, readSize, rounds) in [(65_536, 1_448, 4), (262_144, 16_384, 2), (65_536, 1_447, 2)] {
            for round in 0..<rounds {
                let context = "\(size)/\(readSize), round \(round)"
                let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ round &* 3 &+ readSize) })
                try client.send(payload)
                let wire = client.takeOutput()
                // Each record's end on the wire, and its plaintext.
                var ends: [Int] = [], expected: [Data] = []
                var offset = 0, position = 0
                repeat {
                    let chunk = min(SealedRecordCodec.maximumPlaintext, size - offset)
                    position += 2 + chunk + 16
                    ends.append(position)
                    expected.append(Data(payload[offset..<(offset + chunk)]))
                    offset += chunk
                } while offset < size
                XCTAssertEqual(position, wire.count, context)

                var start = 0, empty = 0
                var delivered: [Data] = []
                while start < wire.count {
                    let end = min(start + readSize, wire.count)
                    let records = try gateway.receive(wire[(wire.startIndex + start)..<(wire.startIndex + end)])
                    let completed = ends.indices.filter { ends[$0] > start && ends[$0] <= end }
                    XCTAssertEqual(records, completed.map { expected[$0] }, "\(context), bytes \(start)..<\(end)")
                    if records.isEmpty { empty += 1 }
                    delivered += records
                    start = end
                }
                XCTAssertEqual(delivered, expected, context)
                if size == 65_536 && readSize == 1_448 {
                    XCTAssertEqual(wire.count, 65_572, context)
                    XCTAssertEqual(empty, 45, "\(context): 45 reads complete nothing, the 46th both records")
                }
            }
        }
        XCTAssertFalse(gateway.hasFailed)
    }

    /// Copies of a codec holding a partial record share its scratch storage until one writes.
    /// One copy finishes the record and starts the next, overwriting the front of its storage; the
    /// other must still open the first record from its own bytes. A copy fed a forged ending fails
    /// alone.
    func testCopiesOfAHoldingCodecStayIndependent() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0x65, session: 0x2D)
        let stream = try smallReadStream([65_519, 40_000, 9], link: client)
        let firstEnd = stream.end(of: 0), secondEnd = stream.end(of: 1)
        var original = SealedRecordCodec(link: gateway)
        XCTAssertEqual(try original.decode(stream.wire[..<4_344]), [])
        XCTAssertEqual(original.bufferedBytes, 4_344)

        var sibling = original
        XCTAssertEqual(try sibling.decode(stream.wire[4_344..<firstEnd]), [stream.plaintexts[0]])
        XCTAssertEqual(try sibling.decode(stream.wire[firstEnd..<(firstEnd + 5_000)]), [])
        XCTAssertEqual(sibling.bufferedBytes, 5_000)
        XCTAssertEqual(original.bufferedBytes, 4_344, "the sibling's reads leave the original's held bytes alone")

        var forged = original
        var ending = Data(stream.wire[4_344..<firstEnd])
        ending[ending.endIndex - 1] ^= 0x20
        XCTAssertThrowsError(try forged.decode(ending)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertEqual(forged.bufferedBytes, 0)

        XCTAssertEqual(try original.decode(stream.wire[4_344..<(firstEnd + 1)]), [stream.plaintexts[0]])
        XCTAssertEqual(try original.decode(stream.wire[(firstEnd + 1)...]), Array(stream.plaintexts[1...]))
        XCTAssertEqual(try sibling.decode(stream.wire[(firstEnd + 5_000)..<secondEnd]), [stream.plaintexts[1]])
        XCTAssertEqual(try sibling.decode(stream.wire[secondEnd...]), [stream.plaintexts[2]])
        XCTAssertThrowsError(try forged.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }

        // The same one level up: a copy of a session holding a partial record.
        let mac = DeviceIdentity(privateKey: repeatedKey(0x73)), phone = DeviceIdentity(privateKey: repeatedKey(0x74))
        let session = Data(repeating: 0x5E, count: 32)
        var sender = try streamClient(mac, to: phone, session: session)
        var receiver = try streamGateway(phone, from: mac, session: session)
        _ = try receiver.receive(sender.takeOutput())
        _ = try sender.receive(receiver.takeOutput())
        _ = try receiver.receive(sender.takeOutput())
        let payloads = [Data(repeating: 0xA1, count: 60_000), Data(repeating: 0xB2, count: 30_000)]
        for payload in payloads { try sender.send(payload) }
        let wire = sender.takeOutput()
        let split = 2 + 60_000 + 16
        XCTAssertEqual(try receiver.receive(wire[..<2_896]), [])
        var twin = receiver
        XCTAssertEqual(try twin.receive(wire[2_896..<(split + 10_000)]), [payloads[0]])
        XCTAssertEqual(try receiver.receive(wire[2_896..<split]), [payloads[0]])
        XCTAssertEqual(try twin.receive(wire[(split + 10_000)...]), [payloads[1]])
        XCTAssertEqual(try receiver.receive(wire[split...]), [payloads[1]])
        XCTAssertFalse(receiver.hasFailed || twin.hasFailed)
    }

    /// The bound and the length checks with a small bound and storage already sized by earlier
    /// records (wire sizes 218, 23, 268 and 18 bytes): a declared length above the bound (301
    /// bytes) fails at the first read past it, a length below the tag fails at its second byte
    /// (also when that byte starts a read), and the bound counts the whole read before anything is
    /// parsed, even a read that would complete a record. Each at the same read as the reference.
    func testBoundAndLengthChecksUnchangedAfterReuse() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0x65, session: 0x2D)
        let bound = 300
        let genuine = try smallReadStream([200, 5, 250, 0], link: client)
        XCTAssertEqual(genuine.wire.count, 527)
        let over = genuine.wire + Data([0x01, 0x2B]) + Data(repeating: 0x33, count: 400)
        let short = genuine.wire + Data([0x00, 0x0F])
        let cases: [(String, Data, [Int], NoiseError?, Int)] = [
            ("genuine", genuine.wire, [1], nil, 4),
            ("genuine", genuine.wire, [13], nil, 4),
            ("over the bound", over, [1], .messageTooLarge, 4),
            ("over the bound", over, [32], .messageTooLarge, 4),
            ("short length", short + Data(repeating: 0x33, count: 40), [1], .invalidMessage, 4),
            // The second read ends after the 0x00; the third is the 0x0F alone.
            ("short length", short, [264], .invalidMessage, 4),
            // 9 bytes held after the first read; 9 + 292 is one past the bound, though the read
            // holds the rest of the third record.
            ("whole read counted", genuine.wire + Data(repeating: 0x00, count: 40), [250, 292], .messageTooLarge, 2),
        ]
        for (name, wire, sizes, error, count) in cases {
            var schedule = SmallReadSchedule(sizes)
            let context = "\(name), \(schedule.description)"
            var codec = SealedRecordCodec(link: gateway, maximumBuffered: bound)
            var reference = ReferenceReader(link: gateway, bound: bound)
            let run = smallReadFeed(wire, &codec, &reference, &schedule, context)
            XCTAssertEqual(run.error, error, context)
            XCTAssertEqual(run.delivered, Array(genuine.plaintexts.prefix(count)), context)
            XCTAssertLessThanOrEqual(run.mostHeld, bound, context)
        }
    }
}

// MARK: - Helpers (names prefixed `SmallRead`/`smallRead`, unique in the target; shared ones in Support.swift)

/// Byte `i` of record `n` is `i * 37 + (n + after) * 11`, truncated.
private func smallReadStream(_ sizes: [Int], link: NoiseTransport, after skipped: Int = 0) throws -> RecordStream {
    try RecordStream(sizes, link: link, after: skipped, scale: 37, step: 11)
}

/// Read sizes: a fixed list used in turn (0 is an empty read), or a seeded mix of empty reads,
/// 1 to 3 bytes, about one TCP segment and up to a little over one record.
private struct SmallReadSchedule {
    private let sizes: [Int]
    private var index = 0
    private var random: SplitMix64?
    let description: String

    init(_ sizes: [Int]) {
        precondition(sizes.contains { $0 > 0 })
        self.sizes = sizes
        description = "reads of \(sizes.map { String($0) }.joined(separator: ", "))"
    }

    init(seed: UInt64) {
        sizes = []
        random = SplitMix64(seed: seed)
        description = "random reads, seed \(seed)"
    }

    mutating func next() -> Int {
        if var random {
            defer { self.random = random }
            switch random.below(8) {
            case 0: return 0
            case 1, 2: return 1 + random.below(3)
            case 3, 4, 5: return 1_440 + random.below(16)
            default: return 1 + random.below(70_000)
            }
        }
        defer { index = (index + 1) % sizes.count }
        return sizes[index]
    }
}

/// `referenceFeed` over `wire` in reads from `schedule`: even reads go in as slices of `wire`, odd
/// ones as copies starting at index 0.
private func smallReadFeed(_ wire: Data, _ codec: inout SealedRecordCodec, _ reference: inout ReferenceReader,
                           _ schedule: inout SmallReadSchedule, _ context: String,
                           file: StaticString = #filePath, line: UInt = #line) -> ReferenceRun {
    referenceFeed(wire, slicesOn: 0, &codec, &reference, context, file: file, line: line) { schedule.next() }
}
