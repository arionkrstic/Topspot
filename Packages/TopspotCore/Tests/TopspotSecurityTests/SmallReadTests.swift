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
        let (client, gateway) = try smallReadLinks()
        let stream = try SmallReadStream([65_519, 17, 65_519, 1_430, 0, 4_096, 65_519, 1, 3_000, 65_518, 100],
                                         link: client)
        var schedules: [SmallReadSchedule] = [[1_447], [1_448], [1_449], [0, 1_448], [1, 1_448, 2]]
            .map { SmallReadSchedule($0) }
        schedules += ([21, 22, 23, 24] as [UInt64]).map { SmallReadSchedule(seed: $0) }
        for var schedule in schedules {
            let label = schedule.description
            var codec = SealedRecordCodec(link: gateway)
            var reference = SmallReadReference(link: gateway, bound: codec.maximumBuffered)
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
        let (client, gateway) = try smallReadLinks()
        let sizes = [3, 65_519, 50, 65_519, 0, 20_000, 65_518, 16, 1_431, 65_519, 1]
        let stream = try SmallReadStream(sizes, link: client)
        // 1: every length split across reads; 7 and 1448: every record but the empty ones split;
        // then empty, 1-, 2- and 1448-byte reads in turn.
        for var schedule in [[1], [7], [1_448], [0, 1, 2, 1_448]].map({ SmallReadSchedule($0) }) {
            let label = schedule.description
            var codec = SealedRecordCodec(link: gateway)
            var reference = SmallReadReference(link: gateway, bound: codec.maximumBuffered)
            let run = smallReadFeed(stream.wire, &codec, &reference, &schedule, label)
            XCTAssertNil(run.error, label)
            XCTAssertEqual(run.delivered, stream.plaintexts, label)
            XCTAssertEqual(codec.bufferedBytes, 0, label)
        }

        // The same after the scratch holds a whole largest record's bytes: the stream again, from
        // a codec that has already read it (counters continue), with each record cut one byte
        // short and then completed, so each opens from storage last filled by a longer record.
        var codec = SealedRecordCodec(link: gateway)
        var reference = SmallReadReference(link: gateway, bound: codec.maximumBuffered)
        var whole = SmallReadSchedule([65_537])
        _ = smallReadFeed(stream.wire, &codec, &reference, &whole, "warm-up")
        let again = try SmallReadStream(sizes, link: client, after: sizes.count)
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
        let (client, gateway) = try smallReadLinks()
        let stream = try SmallReadStream([65_519, 40_000, 9], link: client)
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
        let (client, gateway) = try smallReadLinks()
        let bound = 300
        let genuine = try SmallReadStream([200, 5, 250, 0], link: client)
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
            var reference = SmallReadReference(link: gateway, bound: bound)
            let run = smallReadFeed(wire, &codec, &reference, &schedule, context)
            XCTAssertEqual(run.error, error, context)
            XCTAssertEqual(run.delivered, Array(genuine.plaintexts.prefix(count)), context)
            XCTAssertLessThanOrEqual(run.mostHeld, bound, context)
        }
    }
}

// MARK: - Helpers (names prefixed `SmallRead`/`smallRead`, unique in the target)

/// Both ends of a USB data link from fixed identities and ephemerals.
private func smallReadLinks() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let mac = DeviceIdentity(privateKey: repeatedKey(0x65)), phone = DeviceIdentity(privateKey: repeatedKey(0x66))
    let session = Data(repeating: 0x2D, count: 32)
    var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: session,
                                            transport: .usb, ephemeral: repeatedKey(0x67))
    var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey, sessionHash: session,
                                            armed: .usb, ephemeral: repeatedKey(0x68))
    let (reply, gateway) = try responder.accept(try initiator.start())
    let client = try initiator.finish(reply)
    return (client, gateway)
}

/// SplitMix64 with a fixed seed: every run makes the same splits.
private struct SmallReadRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }
}

/// Read sizes: a fixed list used in turn (0 is an empty read), or a seeded mix of empty reads,
/// 1 to 3 bytes, about one TCP segment and up to a little over one record.
private struct SmallReadSchedule {
    private let sizes: [Int]
    private var index = 0
    private var random: SmallReadRandom?
    let description: String

    init(_ sizes: [Int]) {
        precondition(sizes.contains { $0 > 0 })
        self.sizes = sizes
        description = "reads of \(sizes.map { String($0) }.joined(separator: ", "))"
    }

    init(seed: UInt64) {
        sizes = []
        random = SmallReadRandom(seed: seed)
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

/// Sealed records, one per plaintext (each at most 65519 bytes), as they appear on the wire.
/// `after` skips that many records first, to continue a link that has already sent them.
private struct SmallReadStream {
    var wire = Data()
    var plaintexts: [Data] = []
    /// Where each record's length prefix starts in `wire`.
    var starts: [Int] = []

    init(_ sizes: [Int], link: NoiseTransport, after skipped: Int = 0) throws {
        var codec = SealedRecordCodec(link: link)
        for _ in 0..<skipped { _ = try codec.encode(Data()) }
        for (index, size) in sizes.enumerated() {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ (index + skipped) &* 11) })
            starts.append(wire.count)
            wire.append(try codec.encode(plaintext))
            plaintexts.append(plaintext)
        }
    }

    func end(of record: Int) -> Int { record + 1 < starts.count ? starts[record + 1] : wire.count }
}

/// The decoder's contract, written plainly: the first failure is final; held plus new bytes
/// must fit the bound; the read is appended and records are parsed from the front, a length
/// below the 16-byte tag failing as soon as its two bytes are present and a record opening
/// only once complete.
private struct SmallReadReference {
    private var link: NoiseTransport
    private let bound: Int
    private(set) var held: [UInt8] = []
    private var failed = false

    init(link: NoiseTransport, bound: Int) {
        self.link = link
        self.bound = bound
    }

    mutating func feed(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw NoiseError.wrongState }
        do {
            guard held.count + bytes.count <= bound else { throw NoiseError.messageTooLarge }
            held.append(contentsOf: bytes)
            var start = 0
            var records: [Data] = []
            while held.count - start >= 2 {
                let length = Int(held[start]) << 8 | Int(held[start + 1])
                guard length >= 16 else { throw NoiseError.invalidMessage }
                guard held.count - start >= 2 + length else { break }
                records.append(try link.open(Data(held[(start + 2)..<(start + 2 + length)])))
                start += 2 + length
            }
            held.removeFirst(start)
            return records
        } catch {
            failed = true
            held = []
            throw error
        }
    }
}

/// What one feed delivered.
private struct SmallReadRun {
    var delivered: [Data] = []
    var error: NoiseError?
    var reads = 0
    /// The most bytes the codec held after any successful read.
    var mostHeld = 0
}

/// Feeds `wire` to `codec` and `reference` alike, in reads from `schedule`, and checks after
/// every read that both returned the same records (an empty array when the reference completes
/// none) or failed with the same error, and hold the same number of bytes. Reads alternate
/// between slices of `wire` and copies starting at index 0. Stops at the first failure, after
/// checking that it is final and that nothing is held.
private func smallReadFeed(_ wire: Data, _ codec: inout SealedRecordCodec, _ reference: inout SmallReadReference,
                           _ schedule: inout SmallReadSchedule, _ context: String,
                           file: StaticString = #filePath, line: UInt = #line) -> SmallReadRun {
    var run = SmallReadRun()
    var offset = wire.startIndex
    while offset < wire.endIndex {
        let end = min(offset + schedule.next(), wire.endIndex)
        let bytes = run.reads % 2 == 0 ? wire[offset..<end] : Data(wire[offset..<end])
        let read = run.reads
        run.reads += 1
        offset = end
        let expected: Result<[Data], Error>
        do { expected = .success(try reference.feed(bytes)) } catch { expected = .failure(error) }
        let actual: Result<[Data], Error>
        do { actual = .success(try codec.decode(bytes)) } catch { actual = .failure(error) }
        switch (actual, expected) {
        case let (.success(got), .success(want)):
            if got != want {
                XCTFail("\(context), read \(read): \(got.count) records, reference \(want.count)", file: file, line: line)
            }
            run.delivered += got
        case let (.failure(got), .failure(want)):
            XCTAssertEqual(got as? NoiseError, want as? NoiseError, "\(context), read \(read)", file: file, line: line)
            run.error = got as? NoiseError
            XCTAssertEqual(codec.bufferedBytes, 0, "\(context): nothing is held after a failure", file: file, line: line)
            XCTAssertThrowsError(try codec.decode(Data()), "\(context): the failure is final", file: file, line: line) {
                XCTAssertEqual($0 as? NoiseError, .wrongState, file: file, line: line)
            }
            return run
        default:
            XCTFail("\(context), read \(read): codec \(actual), reference \(expected)", file: file, line: line)
            return run
        }
        if codec.bufferedBytes != reference.held.count {
            XCTFail("\(context), read \(read): holds \(codec.bufferedBytes), reference \(reference.held.count)",
                    file: file, line: line)
        }
        run.mostHeld = max(run.mostHeld, codec.bufferedBytes)
    }
    return run
}
