import Crypto
import Foundation
import TopspotCore
import TopspotSecurity
import XCTest

/// The receive path of a stream data link with bytes delivered in pieces (P2.1 third pass,
/// docs/EFFICIENCY.md "Data path"). `SealedRecordCodec.decode` must give, read by read, exactly
/// what a plain reference reader gives: the same records, the same error at the same read, and
/// the same number of bytes held. `ReceivePathReference` is the decoder's contract written for
/// clarity rather than speed: bound the held plus new bytes, append the read, parse from the front.
final class StreamReceivePathTests: XCTestCase {
    /// Every read size against records of 0, 1, 65518 and 65519 bytes (the largest record) and
    /// sizes around a length prefix and a TCP segment, read back in pieces of 1, 2, 3, 1447, 1448,
    /// 16384, 65537 and 131074 bytes and in seeded random splits.
    func testPieceSizeSweepDeliversEveryRecord() throws {
        let (client, gateway) = try receivePathLinks()
        let stream = try ReceivePathStream([0, 1, 65_518, 2, 15, 16, 17, 1_430, 1_431, 65_519, 0, 1, 65_519, 4_096, 0],
                                           link: client)
        var splitters = [1, 2, 3, 1_447, 1_448, 16_384, 65_537, 131_074].map { ReceivePathSplitter($0) }
        splitters += ([7, 8, 9] as [UInt64]).map { ReceivePathSplitter(seed: $0) }
        for var splitter in splitters {
            let label = splitter.description
            var codec = SealedRecordCodec(link: gateway)
            var reference = ReceivePathReference(link: gateway, bound: codec.maximumBuffered)
            let run = receivePathFeed(stream.wire, &codec, &reference, &splitter, label)
            XCTAssertNil(run.error, label)
            XCTAssertEqual(run.delivered, stream.plaintexts, label)
            XCTAssertEqual(codec.bufferedBytes, 0, label)
            XCTAssertLessThan(run.mostHeld, 65_537, "\(label): less than one whole record is ever held")
        }
    }

    /// The same through `SecureStreamSession`, with sends that split into several records
    /// (65520 bytes and up) and the benchmark's shapes (1448- and 16384-byte reads).
    func testStreamSessionDeliversBoundarySendsInAnyPieces() throws {
        let mac = DeviceIdentity(), phone = DeviceIdentity()
        let session = Data(repeating: 0x2B, count: 32)
        var client = try streamClient(mac, to: phone, session: session, .usb)
        var gateway = try streamGateway(phone, from: mac, session: session, armed: .usb)
        _ = try gateway.receive(client.takeOutput())
        _ = try client.receive(gateway.takeOutput())
        _ = try gateway.receive(client.takeOutput())
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)

        let sizes = [0, 1, 65_518, 65_519, 65_520, 2 * 65_519, 2 * 65_519 + 1, 70_000, 1_448, 65_536]
        var expected: [Data] = [] // One entry per record: a send is split every 65519 bytes.
        for (index, size) in sizes.enumerated() {
            let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ index) })
            try client.send(payload)
            var offset = 0
            repeat {
                let end = min(offset + SealedRecordCodec.maximumPlaintext, size)
                expected.append(Data(payload[offset..<end]))
                offset = end
            } while offset < size
        }
        let wire = client.takeOutput()

        var splitters = [3, 1_447, 1_448, 16_384, 65_537].map { ReceivePathSplitter($0) }
        splitters += ([11, 12] as [UInt64]).map { ReceivePathSplitter(seed: $0) }
        for var splitter in splitters {
            let label = splitter.description
            var reader = gateway
            var delivered: [Data] = []
            var offset = wire.startIndex
            while offset < wire.endIndex {
                let end = min(offset + splitter.next(), wire.endIndex)
                delivered += try reader.receive(wire[offset..<end])
                offset = end
            }
            XCTAssertEqual(delivered.count, expected.count, label)
            XCTAssertTrue(delivered == expected, label)
            XCTAssertFalse(reader.hasFailed, label)
        }

        // A flipped tag bit in the second record fails the session for good, in any pieces.
        var tampered = wire
        let secondEnd = 2 + 16 + 2 + 1 + 16 // Records of 0 and 1 bytes.
        tampered[secondEnd - 1] ^= 0x01
        for size in [1, 1_448, 65_537] {
            var reader = gateway
            var delivered: [Data] = []
            var failure: Error?
            var offset = tampered.startIndex
            while offset < tampered.endIndex, failure == nil {
                let end = min(offset + size, tampered.endIndex)
                do { delivered += try reader.receive(tampered[offset..<end]) } catch { failure = error }
                offset = end
            }
            XCTAssertEqual(failure as? NoiseError, .decryptFailed, "reads of \(size)")
            XCTAssertLessThanOrEqual(delivered.count, 1, "reads of \(size)")
            XCTAssertEqual(delivered, Array(expected.prefix(delivered.count)), "reads of \(size)")
            XCTAssertTrue(reader.hasFailed, "reads of \(size)")
            XCTAssertThrowsError(try reader.receive(Data())) { XCTAssertEqual($0 as? DataLinkError, .wrongState) }
        }
    }

    /// One flipped bit in the length prefix (both bytes, high and low bits, and a length below
    /// the tag), the body (first, middle, last byte) or the tag (first, last byte) of each record.
    /// The codec matches the reference at every read, delivers only genuine records before the
    /// flipped one, and fails (or, for a longer length, waits for bytes that never come).
    func testTamperedRecordsFailAtTheSameReadAsTheReference() throws {
        let (client, gateway) = try receivePathLinks()
        let small = try ReceivePathStream([5, 300, 0, 17, 1], link: client)
        let large = try ReceivePathStream([5, 65_519, 1], link: client)
        let cases: [(ReceivePathStream, [Int])] = [(small, [1, 2, 3, 1_447, 1_448]),
                                                   (large, [1_447, 1_448, 16_384, 65_537])]
        for (stream, sizes) in cases {
            for record in stream.starts.indices {
                let start = stream.starts[record], end = stream.end(of: record)
                let body = start + 2, tag = end - 16
                var flips: [(position: Int, mask: UInt8, place: String)] = [
                    (start, 0x01, "prefix high"), (start, 0x80, "prefix high"),
                    (start + 1, 0x01, "prefix low"), (start + 1, 0x80, "prefix low"),
                    (tag, 0x01, "tag first"), (end - 1, 0x80, "tag last"),
                ]
                if stream.wire[start] == 0 {
                    // Low byte to 0x0F: a length of 15, below the tag.
                    flips.append((start + 1, stream.wire[start + 1] ^ 0x0F, "prefix short"))
                }
                if body < tag {
                    flips.append((body, 0x01, "body first"))
                    flips.append(((body + tag) / 2, 0x10, "body middle"))
                    flips.append((tag - 1, 0x80, "body last"))
                }
                for flip in flips {
                    var wire = stream.wire
                    wire[flip.position] ^= flip.mask
                    var splitters = sizes.map { ReceivePathSplitter($0) }
                    splitters.append(ReceivePathSplitter(seed: UInt64(flip.position)))
                    for var splitter in splitters {
                        let context = "record \(record), \(flip.place) ^ \(flip.mask), \(splitter.description)"
                        var codec = SealedRecordCodec(link: gateway)
                        var reference = ReceivePathReference(link: gateway, bound: codec.maximumBuffered)
                        let run = receivePathFeed(wire, &codec, &reference, &splitter, context)
                        XCTAssertLessThanOrEqual(run.delivered.count, record, context)
                        XCTAssertEqual(run.delivered, Array(stream.plaintexts.prefix(run.delivered.count)), context)
                        if flip.place == "prefix short" {
                            XCTAssertEqual(run.error, .invalidMessage, context)
                        } else if flip.place.hasPrefix("prefix") {
                            XCTAssertTrue(run.error != nil || codec.bufferedBytes > 0, "\(context): fails or waits")
                        } else {
                            XCTAssertEqual(run.error, .decryptFailed, context)
                        }
                    }
                }
            }
        }
    }

    /// A stream cut inside each record (after one prefix byte, after the prefix, mid-body, at
    /// the tag, one byte short) delivers every earlier record, holds exactly the bytes of the cut
    /// record, and delivers the rest once the remainder arrives.
    func testTruncatedStreamsHoldThePartialRecordAndResume() throws {
        let (client, gateway) = try receivePathLinks()
        let stream = try ReceivePathStream([5, 300, 0, 65_519, 1], link: client)
        for record in stream.starts.indices {
            let start = stream.starts[record], end = stream.end(of: record)
            let cuts = [("prefix", start + 1), ("length", start + 2), ("body", start + 2 + (end - 18 - start) / 2),
                        ("tag", end - 16), ("last byte", end - 1)]
            for (place, cut) in cuts {
                for size in [7, 1_448, 65_537] {
                    let context = "record \(record), cut in \(place), reads of \(size)"
                    var codec = SealedRecordCodec(link: gateway)
                    var reference = ReceivePathReference(link: gateway, bound: codec.maximumBuffered)
                    var splitter = ReceivePathSplitter(size)
                    let head = receivePathFeed(stream.wire[..<cut], &codec, &reference, &splitter, context)
                    XCTAssertNil(head.error, context)
                    XCTAssertEqual(head.delivered, Array(stream.plaintexts.prefix(record)), context)
                    XCTAssertEqual(codec.bufferedBytes, cut - start, context)
                    let tail = receivePathFeed(stream.wire[cut...], &codec, &reference, &splitter, context)
                    XCTAssertNil(tail.error, context)
                    XCTAssertEqual(head.delivered + tail.delivered, stream.plaintexts, context)
                    XCTAssertEqual(codec.bufferedBytes, 0, context)
                }
            }
        }
    }

    /// A peer that sends a length prefix and then dribbles bytes: the codec never holds a whole
    /// record (the read that completes one opens it), whether the record is genuine or forged.
    func testDribbledRecordsNeverHoldMoreThanOneRecord() throws {
        let (client, gateway) = try receivePathLinks()
        let stream = try ReceivePathStream([65_519, 65_519, 3], link: client)
        var codec = SealedRecordCodec(link: gateway)
        var reference = ReceivePathReference(link: gateway, bound: codec.maximumBuffered)
        var prefix = ReceivePathSplitter(2), dribble = ReceivePathSplitter(3)
        let first = receivePathFeed(stream.wire[..<2], &codec, &reference, &prefix, "genuine prefix")
        let rest = receivePathFeed(stream.wire[2...], &codec, &reference, &dribble, "genuine dribble")
        XCTAssertNil(rest.error)
        XCTAssertEqual(first.delivered + rest.delivered, stream.plaintexts)
        XCTAssertLessThan(rest.mostHeld, 65_537)
        XCTAssertEqual(codec.bufferedBytes, 0)

        // A forged record of the largest length: held up to its last byte, then refused.
        var random = ReceivePathRandom(seed: 0xF0F0)
        let forged = Data([0xFF, 0xFF]) + Data((0..<65_535).map { _ in UInt8(truncatingIfNeeded: random.next()) })
        var victim = SealedRecordCodec(link: gateway)
        var model = ReceivePathReference(link: gateway, bound: victim.maximumBuffered)
        var forgedPrefix = ReceivePathSplitter(2), forgedDribble = ReceivePathSplitter(1)
        _ = receivePathFeed(forged[..<2], &victim, &model, &forgedPrefix, "forged prefix")
        let refused = receivePathFeed(forged[2...], &victim, &model, &forgedDribble, "forged dribble")
        XCTAssertEqual(refused.error, .decryptFailed)
        XCTAssertEqual(refused.delivered, [])
        XCTAssertEqual(refused.reads, 65_535, "refused only at the byte that completes it")
        XCTAssertEqual(refused.mostHeld, 65_536)

        // A length above a small bound: refused at the first byte past the bound, never held.
        var bounded = SealedRecordCodec(link: gateway, maximumBuffered: 100)
        var boundedModel = ReceivePathReference(link: gateway, bound: 100)
        var single = ReceivePathSplitter(1)
        let claim = Data([0x00, 0xC8]) + Data(repeating: 0xA5, count: 198)
        let over = receivePathFeed(claim, &bounded, &boundedModel, &single, "bound 100")
        XCTAssertEqual(over.error, .messageTooLarge)
        XCTAssertEqual(over.reads, 101)
        XCTAssertEqual(over.mostHeld, 100)
    }

    /// The bound counts held plus new bytes before anything is parsed, even when the read
    /// completes records (the check the decoder has always made first).
    func testBoundCountsTheWholeReadEvenWhenItCompletesRecords() throws {
        let (client, gateway) = try receivePathLinks()
        let stream = try ReceivePathStream(Array(repeating: 0, count: 12), link: client)
        XCTAssertEqual(stream.wire.count, 12 * 18)

        var fits = SealedRecordCodec(link: gateway, maximumBuffered: 200)
        XCTAssertEqual(try fits.decode(stream.wire[..<1]), [])
        XCTAssertEqual(fits.bufferedBytes, 1)
        XCTAssertEqual(try fits.decode(stream.wire[1..<200]), Array(repeating: Data(), count: 11))
        XCTAssertEqual(fits.bufferedBytes, 2)
        XCTAssertEqual(try fits.decode(stream.wire[200...]), [Data()])
        XCTAssertEqual(fits.bufferedBytes, 0)

        var over = SealedRecordCodec(link: gateway, maximumBuffered: 200)
        XCTAssertEqual(try over.decode(stream.wire[..<1]), [])
        XCTAssertThrowsError(try over.decode(stream.wire[1..<201])) { XCTAssertEqual($0 as? NoiseError, .messageTooLarge) }
        XCTAssertThrowsError(try over.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        XCTAssertEqual(over.bufferedBytes, 0)

        var whole = SealedRecordCodec(link: gateway, maximumBuffered: 200)
        XCTAssertThrowsError(try whole.decode(stream.wire[..<201])) { XCTAssertEqual($0 as? NoiseError, .messageTooLarge) }
    }
}

// MARK: - Helpers (names prefixed `ReceivePath`/`receivePath`, unique in the target)

/// Both ends of a USB data link from fixed identities and ephemerals.
private func receivePathLinks() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let mac = DeviceIdentity(privateKey: repeatedKey(0x61)), phone = DeviceIdentity(privateKey: repeatedKey(0x62))
    let session = Data(repeating: 0x3C, count: 32)
    var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: session,
                                            transport: .usb, ephemeral: repeatedKey(0x63))
    var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey, sessionHash: session,
                                            armed: .usb, ephemeral: repeatedKey(0x64))
    let (reply, gateway) = try responder.accept(try initiator.start())
    let client = try initiator.finish(reply)
    return (client, gateway)
}

/// SplitMix64 with a fixed seed: every run makes the same splits and bytes.
private struct ReceivePathRandom {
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

/// Read sizes: one fixed size, or a seeded mix of 1 to 3 bytes (splitting length prefixes),
/// about one TCP segment, and anything up to a little over one record.
private struct ReceivePathSplitter {
    private let fixed: Int?
    private var random: ReceivePathRandom
    let description: String

    init(_ size: Int) {
        fixed = size
        random = ReceivePathRandom(seed: 0)
        description = "reads of \(size)"
    }

    init(seed: UInt64) {
        fixed = nil
        random = ReceivePathRandom(seed: seed)
        description = "random reads, seed \(seed)"
    }

    mutating func next() -> Int {
        if let size = fixed { return max(1, size) }
        switch random.below(4) {
        case 0: return 1 + random.below(3)
        case 1: return 1_447 + random.below(3)
        default: return 1 + random.below(70_000)
        }
    }
}

/// Sealed records, one per plaintext (each at most 65519 bytes), as they appear on the wire.
private struct ReceivePathStream {
    var wire = Data()
    var plaintexts: [Data] = []
    /// Where each record's length prefix starts in `wire`.
    var starts: [Int] = []

    init(_ sizes: [Int], link: NoiseTransport) throws {
        var codec = SealedRecordCodec(link: link)
        for (index, size) in sizes.enumerated() {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index &* 7) })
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
private struct ReceivePathReference {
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
private struct ReceivePathRun {
    var delivered: [Data] = []
    var error: NoiseError?
    var reads = 0
    /// The most bytes the codec held after any successful read.
    var mostHeld = 0
}

/// Feeds `wire` to `codec` and `reference` alike, in reads from `splitter`, and checks after
/// every read that both returned the same records or failed with the same error, and hold the
/// same number of bytes. Odd reads go in as slices of `wire` (a start index other than zero),
/// even ones as copies. Stops at the first failure, after checking that it is final.
private func receivePathFeed(_ wire: Data, _ codec: inout SealedRecordCodec, _ reference: inout ReceivePathReference,
                             _ splitter: inout ReceivePathSplitter, _ context: String,
                             file: StaticString = #filePath, line: UInt = #line) -> ReceivePathRun {
    var run = ReceivePathRun()
    var offset = wire.startIndex
    while offset < wire.endIndex {
        let end = min(offset + splitter.next(), wire.endIndex)
        let bytes = run.reads % 2 == 1 ? wire[offset..<end] : Data(wire[offset..<end])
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
