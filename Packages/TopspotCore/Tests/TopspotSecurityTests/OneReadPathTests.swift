import Crypto
import Foundation
import TopspotCore
import XCTest
@testable import TopspotSecurity

/// Whole records in one read (P2.1 fifth pass, docs/EFFICIENCY.md "Data path"). Every record is now
/// opened from the codec's scratch storage: a record that arrives whole is copied there first, its
/// nonce is written in front of it, and swift-crypto gets the combined form (nonce, ciphertext, tag).
/// Read by read the codec must give exactly what a plain reference reader gives, which opens each
/// record with `NoiseTransport.open` from a copy of its own bytes: the same records, the same error
/// at the same read and the same bytes held, whatever the read's `startIndex`, whatever earlier
/// records left in the scratch storage, and with copies of a codec independent of each other.
final class OneReadPathTests: XCTestCase {
    /// One to all records a read, each read starting and ending on a record boundary, delivered as
    /// slices of the stream, as copies starting at index 0, and as slices of a larger buffer with
    /// other bytes on both sides. Sizes around the tag, a TCP segment and the largest record, with
    /// small records after large ones so the scratch holds stale bytes of a longer record.
    func testWholeRecordsPerReadMatchTheReference() throws {
        let (client, gateway) = try oneReadLinks()
        let sizes = [0, 1, 15, 16, 17, 1_430, 1_431, 4_096, 16_384, 65_518, 65_519, 2, 65_519, 0]
        let stream = try OneReadStream(sizes, link: client)
        for group in [1, 2, 3, 5, sizes.count] {
            let reads = stream.wholeReads(group)
            for form in OneReadForm.allCases {
                let label = "\(group) records a read, \(form)"
                var codec = SealedRecordCodec(link: gateway)
                var reference = OneReadReference(link: gateway, bound: codec.maximumBuffered)
                let run = oneReadFeed(reads.map { form.deliver(stream.wire[$0.range]) }, &codec, &reference, label)
                XCTAssertNil(run.error, label)
                XCTAssertEqual(run.delivered, stream.plaintexts, label)
                XCTAssertEqual(run.perRead, reads.map { $0.records }, "\(label): each read returns exactly its records")
                XCTAssertEqual(codec.bufferedBytes, 0, label)
            }
        }
    }

    /// Reads that finish a held record, carry whole records and start the next: every third record
    /// is cut after one length byte, after the length, mid-body, at its tag or one byte short, and
    /// the records between arrive whole in the read that completes the cut one.
    func testReadsThatFinishOneRecordCarryWholeOnesAndStartAnother() throws {
        let (client, gateway) = try oneReadLinks()
        let sizes = [65_519, 17, 0, 1_431, 65_519, 3, 16_384, 65_518, 1, 65_519, 100]
        let stream = try OneReadStream(sizes, link: client)
        for offset in [1, 2, 9, -16, -1] {
            var cuts: [Int] = []
            for record in stride(from: 0, to: sizes.count, by: 3) {
                let start = stream.starts[record], end = stream.end(of: record)
                let cut = offset > 0 ? start + offset : end + offset
                if cut > start, cut < end { cuts.append(cut) }
            }
            let bounds = [0] + cuts + [stream.wire.count]
            for form in OneReadForm.allCases {
                let label = "cut at \(offset), \(form)"
                var codec = SealedRecordCodec(link: gateway)
                var reference = OneReadReference(link: gateway, bound: codec.maximumBuffered)
                let reads = zip(bounds, bounds.dropFirst()).map { form.deliver(stream.wire[$0..<$1]) }
                let run = oneReadFeed(reads, &codec, &reference, label)
                XCTAssertNil(run.error, label)
                XCTAssertEqual(run.delivered, stream.plaintexts, label)
                XCTAssertEqual(codec.bufferedBytes, 0, label)
            }
        }
    }

    /// One flipped bit in a record's length (either byte), body (first, middle, last) or tag (first,
    /// last), or a length below the tag, with the records read one, two or four at a time. The
    /// codec fails at the same read as the reference with the same error (or, for a longer length,
    /// holds the same bytes), never returns the tampered record or anything after it, and the
    /// failure is final.
    func testTamperedRecordFailsAtTheSameReadAsTheReference() throws {
        let (client, gateway) = try oneReadLinks()
        let sizes = [100, 65_519, 17, 1_431]
        let stream = try OneReadStream(sizes, link: client)
        for record in sizes.indices {
            let start = stream.starts[record], end = stream.end(of: record)
            let places: [(name: String, index: Int, mask: UInt8)] = [
                ("length high", start, 0x80), ("length low", start + 1, 0x01),
                ("body first", start + 2, 0x01), ("body middle", start + 2 + (end - start - 18) / 2, 0x10),
                ("body last", end - 17, 0x80), ("tag first", end - 16, 0x01), ("tag last", end - 1, 0x40),
            ]
            var variants: [(name: String, wire: Data)] = []
            for place in places where place.index >= start && place.index < end {
                var wire = stream.wire
                wire[place.index] ^= place.mask
                variants.append((place.name, wire))
            }
            var belowTag = stream.wire
            belowTag[start] = 0x00
            belowTag[start + 1] = 0x0F
            variants.append(("length below the tag", belowTag))
            for variant in variants {
                for group in [1, 2, sizes.count] {
                    let label = "record \(record), \(variant.name), \(group) a read"
                    var codec = SealedRecordCodec(link: gateway)
                    var reference = OneReadReference(link: gateway, bound: codec.maximumBuffered)
                    let reads = stream.wholeReads(group).map { variant.wire[$0.range] }
                    let run = oneReadFeed(reads, &codec, &reference, label)
                    XCTAssertTrue(run.error != nil || codec.bufferedBytes > 0, "\(label): fails or waits")
                    XCTAssertLessThanOrEqual(run.delivered.count, record, "\(label): nothing from the tampered record on")
                    XCTAssertEqual(run.delivered, Array(stream.plaintexts.prefix(run.delivered.count)), label)
                    if variant.name == "length below the tag" {
                        XCTAssertEqual(run.error, .invalidMessage, label)
                    } else if !variant.name.hasPrefix("length") {
                        XCTAssertEqual(run.error, .decryptFailed, label)
                    }
                }
            }
        }
    }

    /// A read carrying every record before one whole and that one cut short (after one length byte,
    /// two, three, mid-body, at the tag, one byte short), then the rest in one read: the first read
    /// returns the whole records and holds exactly the cut one's bytes, the second returns the rest.
    func testCutReadsHoldWhatTheReferenceHolds() throws {
        let (client, gateway) = try oneReadLinks()
        let sizes = [0, 17, 65_519, 1_431, 16]
        let stream = try OneReadStream(sizes, link: client)
        for record in sizes.indices {
            let start = stream.starts[record], end = stream.end(of: record)
            let cuts = Set([start + 1, start + 2, start + 3, (start + end) / 2, end - 16, end - 1])
                .filter { $0 > start && $0 < end }
                .sorted()
            for cut in cuts {
                for form in OneReadForm.allCases {
                    let label = "record \(record) cut at \(cut - start), \(form)"
                    var codec = SealedRecordCodec(link: gateway)
                    var reference = OneReadReference(link: gateway, bound: codec.maximumBuffered)
                    let head = oneReadFeed([form.deliver(stream.wire[0..<cut])], &codec, &reference, label)
                    XCTAssertNil(head.error, label)
                    XCTAssertEqual(head.delivered, Array(stream.plaintexts.prefix(record)), label)
                    XCTAssertEqual(codec.bufferedBytes, cut - start, label)
                    let rest = oneReadFeed([form.deliver(stream.wire[cut..<stream.wire.count])], &codec, &reference, label)
                    XCTAssertNil(rest.error, label)
                    XCTAssertEqual(head.delivered + rest.delivered, stream.plaintexts, label)
                    XCTAssertEqual(codec.bufferedBytes, 0, label)
                }
            }
        }
    }

    /// The bound counts the bytes held plus the whole read, even when every record in the read is
    /// whole: a read exactly at the bound opens its records, one byte over is refused before any
    /// record opens (nothing returned, failure final), and a held record counts against the next
    /// read.
    func testBoundCountsTheWholeReadOfWholeRecords() throws {
        let (client, gateway) = try oneReadLinks()
        let stream = try OneReadStream([40, 22, 60], link: client) // 58, 40 and 78 bytes on the wire
        let firstTwo = stream.end(of: 1)
        XCTAssertEqual(firstTwo, 98)
        let schedules: [(bound: Int, cuts: [Int], refusedAt: Int?)] = [
            (98, [98], nil), // Two whole records exactly at the bound, then the last record.
            (97, [98], 0), // The same read one byte over.
            (78, [58, 98], nil), // One record a read; the largest is exactly the bound.
            (77, [58, 98], 2), // The largest one byte over.
            (98, [68], 1), // 10 bytes held, then 30 + 78 more: 118 over 98, though it would complete both.
            (118, [68], nil), // The same within the bound.
        ]
        for schedule in schedules {
            let label = "bound \(schedule.bound), cuts \(schedule.cuts)"
            var codec = SealedRecordCodec(link: gateway, maximumBuffered: schedule.bound)
            var reference = OneReadReference(link: gateway, bound: schedule.bound)
            let bounds = [0] + schedule.cuts + [stream.wire.count]
            let reads = zip(bounds, bounds.dropFirst()).map { stream.wire[$0..<$1] }
            let run = oneReadFeed(reads, &codec, &reference, label)
            if let refused = schedule.refusedAt {
                XCTAssertEqual(run.error, .messageTooLarge, label)
                XCTAssertEqual(run.perRead.count, refused, "\(label): refused at read \(refused)")
            } else {
                XCTAssertNil(run.error, label)
                XCTAssertEqual(run.delivered, stream.plaintexts, label)
            }
        }
    }

    /// `CipherState.decrypt(associated:sealedAfterNonceIn:count:)` against `decrypt(associated:ciphertext:)`
    /// at fixed counters, including both halves of the counter and the last usable value, from a
    /// scratch that does not start at index 0 and has other bytes after the record: the same
    /// plaintext and counter, the nonce written in the 12 bytes in front, nothing else changed.
    /// Then the known answers of `DataPathAllocationTests` (fixed key 00..1f), a tampered record
    /// and a short one refused without spending the counter, exhaustion, and no key.
    func testInPlaceOpenMatchesOpenAtFixedCounters() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        let counters: [UInt64] = [0, 1, 2, 0xFFFF_FFFF, 0x1_0000_0000, UInt64.max - 1]
        for counter in counters {
            for size in [0, 1, 64, 65_519] {
                let label = "counter \(counter), \(size) B"
                var sender = CipherState(key: key, testingNonce: counter)
                let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
                let sealed = try sender.encrypt(associated: Data(), plaintext: plaintext)
                var viaOpen = CipherState(key: key, testingNonce: counter)
                let expected = try viaOpen.decrypt(associated: Data(), ciphertext: sealed)

                let outer = Data(repeating: 0xC3, count: 5 + 12) + sealed + Data(repeating: 0x3C, count: 9)
                var scratch = outer[5...]
                var inPlace = CipherState(key: key, testingNonce: counter)
                let opened = try inPlace.decrypt(associated: Data(), sealedAfterNonceIn: &scratch, count: sealed.count)
                XCTAssertEqual(opened, expected, label)
                XCTAssertEqual(opened, plaintext, label)
                XCTAssertEqual(opened.startIndex, 0, label)
                XCTAssertEqual(inPlace.nonce, viaOpen.nonce, label)
                XCTAssertEqual(scratch.startIndex, 5, label)
                XCTAssertEqual(Data(scratch.prefix(12)), try CipherState.nonce(counter).withUnsafeBytes { Data($0) }, label)
                XCTAssertEqual(Data(scratch.dropFirst(12).prefix(sealed.count)), sealed, label)
                XCTAssertEqual(Data(scratch.suffix(9)), Data(repeating: 0x3C, count: 9), label)
                XCTAssertEqual(Data(outer.prefix(5 + 12)), Data(repeating: 0xC3, count: 5 + 12), "\(label): a copy, not the outer buffer")
            }
        }

        let record = oneReadHex("3c764971a7cb8e6f7742cea9bd6a627605b75a0f") // "last" at 2^64 - 2
        var receiver = CipherState(key: key, testingNonce: UInt64.max - 1)
        var tampered = Data(count: 12) + record
        tampered[tampered.startIndex + 12] ^= 0x01
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), sealedAfterNonceIn: &tampered, count: record.count)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(receiver.nonce, UInt64.max - 1)
        var short = Data(count: 12) + record.prefix(15)
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), sealedAfterNonceIn: &short, count: 15)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(receiver.nonce, UInt64.max - 1)
        var genuine = Data(count: 12) + record
        XCTAssertEqual(try receiver.decrypt(associated: Data(), sealedAfterNonceIn: &genuine, count: record.count),
                       Data("last".utf8))
        XCTAssertEqual(receiver.nonce, UInt64.max)
        var again = Data(count: 12) + record
        XCTAssertThrowsError(try receiver.decrypt(associated: Data(), sealedAfterNonceIn: &again, count: record.count)) {
            XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
        }

        var fresh = CipherState(key: key)
        var first = Data(count: 12) + oneReadHex("7ed13042d9a817d4a9b9ffada55b61682a8d3073bf") // "first" at 0
        XCTAssertEqual(try fresh.decrypt(associated: Data(), sealedAfterNonceIn: &first, count: 21), Data("first".utf8))
        XCTAssertEqual(fresh.nonce, 1)

        var keyless = CipherState()
        var clear = Data(count: 12) + Data("open".utf8)
        XCTAssertEqual(try keyless.decrypt(associated: Data(), sealedAfterNonceIn: &clear, count: 4), Data("open".utf8))
    }

    /// The codec at the last usable counter, the record read whole or split after one, two or
    /// eleven bytes: it opens ("last", the known answer of `DataPathAllocationTests`), the same
    /// record again fails with `nonceExhausted`, and the failure is final.
    func testCodecOpensInPlaceUpToTheExhaustionBound() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        let link = NoiseTransport(sender: CipherState(key: key), receiver: CipherState(key: key, testingNonce: UInt64.max - 1),
                                  handshakeHash: Data(repeating: 0, count: 32))
        let record = oneReadHex("00143c764971a7cb8e6f7742cea9bd6a627605b75a0f")
        for split in [0, 1, 2, 11] {
            var codec = SealedRecordCodec(link: link)
            if split > 0 {
                XCTAssertEqual(try codec.decode(record[..<split]), [], "split \(split)")
                XCTAssertEqual(try codec.decode(record[split...]), [Data("last".utf8)], "split \(split)")
            } else {
                XCTAssertEqual(try codec.decode(record), [Data("last".utf8)])
            }
            XCTAssertThrowsError(try codec.decode(record), "split \(split)") {
                XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
            }
            XCTAssertEqual(codec.bufferedBytes, 0)
            XCTAssertThrowsError(try codec.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        }
    }

    /// Copies of a codec whose scratch storage has opened whole records: one opens the next genuine
    /// record, one is fed a forged copy of it and fails, and the third still opens the genuine one
    /// and the record after it. The nonce each copy writes into the shared storage stays its own.
    func testCopiesOfACodecStayIndependentAfterWholeReads() throws {
        let (client, gateway) = try oneReadLinks()
        let stream = try OneReadStream([65_519, 40, 1_000, 65_519], link: client)
        var codec = SealedRecordCodec(link: gateway)
        XCTAssertEqual(try codec.decode(stream.wire[0..<stream.end(of: 1)]), Array(stream.plaintexts[0...1]))
        var forgedCopy = codec, laterCopy = codec
        let next = stream.wire[stream.starts[2]..<stream.end(of: 2)]
        XCTAssertEqual(try codec.decode(next), [stream.plaintexts[2]])
        var forged = Data(next)
        forged[forged.startIndex + 30] ^= 0x04
        XCTAssertThrowsError(try forgedCopy.decode(forged)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertEqual(try laterCopy.decode(next), [stream.plaintexts[2]])
        let last = stream.wire[stream.starts[3]...]
        XCTAssertEqual(try codec.decode(last), [stream.plaintexts[3]])
        XCTAssertEqual(try laterCopy.decode(Data(last)), [stream.plaintexts[3]])
        XCTAssertThrowsError(try forgedCopy.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
    }

    /// Whole sends read at once through `SecureStreamSession`: the key confirmation and the first
    /// two sends in one read, then sends of 1 to 3 records (65519, 65520, 131038, 131039 bytes) a
    /// read in each delivery form, several sends in one read, and the gateway's records back.
    func testSessionDeliversWholeSendsReadAtOnce() throws {
        let mac = DeviceIdentity(privateKey: repeatedKey(0x79)), phone = DeviceIdentity(privateKey: repeatedKey(0x7A))
        let session = Data(repeating: 0x4E, count: 32)
        var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session,
                                             transport: .usb, ephemeral: repeatedKey(0x7B))
        var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session,
                                              armed: .usb, ephemeral: repeatedKey(0x7C))
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [])
        let sizes = [0, 1, 65_519, 65_520, 131_038, 131_039, 17]
        let sends = sizes.map { size in Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ size) }) }

        try client.send(sends[0])
        try client.send(sends[1])
        XCTAssertEqual(try gateway.receive(OneReadForm.padded.deliver(client.takeOutput())), [sends[0], sends[1]])
        XCTAssertTrue(gateway.isEstablished)

        for index in 2..<sends.count {
            try client.send(sends[index])
            let form = OneReadForm.allCases[index % OneReadForm.allCases.count]
            let records = try gateway.receive(form.deliver(client.takeOutput()))
            XCTAssertEqual(records.count, max(1, (sizes[index] + 65_518) / 65_519), "send \(index)")
            XCTAssertEqual(oneReadJoined(records), sends[index], "send \(index)")
        }

        try client.send(sends[2])
        try client.send(sends[1])
        try client.send(sends[6])
        XCTAssertEqual(oneReadJoined(try gateway.receive(client.takeOutput())), sends[2] + sends[1] + sends[6])
        try gateway.send(sends[5])
        XCTAssertEqual(oneReadJoined(try client.receive(OneReadForm.padded.deliver(gateway.takeOutput()))), sends[5])
    }
}

// MARK: - Helpers (names prefixed `OneRead`/`oneRead`, unique in the target)

/// Both ends of a USB data link from fixed identities and ephemerals.
private func oneReadLinks() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let mac = DeviceIdentity(privateKey: repeatedKey(0x75)), phone = DeviceIdentity(privateKey: repeatedKey(0x76))
    let session = Data(repeating: 0x3B, count: 32)
    var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: session,
                                            transport: .usb, ephemeral: repeatedKey(0x77))
    var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey, sessionHash: session,
                                            armed: .usb, ephemeral: repeatedKey(0x78))
    let (reply, gateway) = try responder.accept(try initiator.start())
    let client = try initiator.finish(reply)
    return (client, gateway)
}

private func oneReadHex(_ string: String) -> Data {
    let digits = Array(string.utf8)
    return Data(stride(from: 0, to: digits.count, by: 2).map {
        UInt8(String(decoding: digits[$0..<($0 + 2)], as: UTF8.self), radix: 16)!
    })
}

private func oneReadJoined(_ records: [Data]) -> Data {
    var joined = Data()
    for record in records { joined.append(record) }
    return joined
}

/// How a read reaches the codec: a slice of the stream (its `startIndex` is where it starts in the
/// stream), a copy starting at index 0, or a slice of a larger buffer with other bytes before and
/// after it.
private enum OneReadForm: CaseIterable, CustomStringConvertible {
    case slice, copy, padded

    func deliver(_ bytes: Data) -> Data {
        switch self {
        case .slice:
            return bytes
        case .copy:
            return Data(bytes)
        case .padded:
            var outer = Data(repeating: 0xA5, count: 7)
            outer.append(bytes)
            outer.append(Data(repeating: 0x5A, count: 5))
            return outer[7..<(7 + bytes.count)]
        }
    }

    var description: String {
        switch self {
        case .slice: return "slices"
        case .copy: return "copies"
        case .padded: return "slices of a padded buffer"
        }
    }
}

/// Sealed records, one per plaintext (each at most 65519 bytes), as they appear on the wire.
private struct OneReadStream {
    var wire = Data()
    var plaintexts: [Data] = []
    /// Where each record's length prefix starts in `wire`.
    var starts: [Int] = []

    init(_ sizes: [Int], link: NoiseTransport) throws {
        var codec = SealedRecordCodec(link: link)
        for (index, size) in sizes.enumerated() {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ index &* 13 &+ 5) })
            starts.append(wire.count)
            wire.append(try codec.encode(plaintext))
            plaintexts.append(plaintext)
        }
    }

    func end(of record: Int) -> Int { record + 1 < starts.count ? starts[record + 1] : wire.count }

    /// Reads of `group` whole records each (the last may carry fewer), with how many each carries.
    func wholeReads(_ group: Int) -> [(range: Range<Int>, records: Int)] {
        stride(from: 0, to: starts.count, by: group).map { first in
            let last = min(first + group, starts.count) - 1
            return (starts[first]..<end(of: last), last - first + 1)
        }
    }
}

/// The decoder's contract, written plainly: the first failure is final; held plus new bytes must
/// fit the bound; the read is appended and records are parsed from the front, a length below the
/// 16-byte tag failing as soon as its two bytes are present and a record opening, with
/// `NoiseTransport.open` from a copy of its own bytes, only once complete.
private struct OneReadReference {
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
private struct OneReadRun {
    var delivered: [Data] = []
    /// Records returned by each successful read.
    var perRead: [Int] = []
    var error: NoiseError?
}

/// Feeds `reads` to `codec` and `reference` alike and checks after every read that both returned
/// the same records or failed with the same error, and hold the same number of bytes. Stops at the
/// first failure, after checking that it is final and that nothing is held.
private func oneReadFeed(_ reads: [Data], _ codec: inout SealedRecordCodec, _ reference: inout OneReadReference,
                         _ context: String, file: StaticString = #filePath, line: UInt = #line) -> OneReadRun {
    var run = OneReadRun()
    for (read, bytes) in reads.enumerated() {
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
            run.perRead.append(got.count)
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
    }
    return run
}
