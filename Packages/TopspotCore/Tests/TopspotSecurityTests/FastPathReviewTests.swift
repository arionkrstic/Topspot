import Crypto
import Foundation
import TopspotCore
import XCTest
@testable import TopspotSecurity

// Adversarial review of the fast receive path (docs/SECURITY.md, "Fast receive path review";
// EFFICIENCY.md changes #19-#34): `SealedRecordCodec`'s scratch storage and in-place open,
// `CipherState.decrypt(associated:sealedAfterNonceIn:count:)`, `SecureStreamSession`'s codec kept
// outside its phase, and `BluetoothDataChannel`'s head-indexed backlog under re-entrancy.
//
// The differential fuzzer feeds the codec and `ReferenceReader` (Support.swift) the same seeded,
// mutated record streams in random reads, some of them slices of larger buffers with junk around
// them, and checks after every read that both returned the same records or the same error and
// hold the same bytes (`referenceRead`). The targeted tests pin each edge the review checked.

/// What the fuzzer does to a genuine record stream before delivering it.
private enum FastPathMutation: Int, CaseIterable {
    case intact, bitFlip, lengthField, duplicate, reorder, drop, truncate, trailingJunk
}

/// A plaintext size for the fuzzer: mostly small, sometimes a few KB, now and then the largest
/// record (length 65535) or one just under it, and tag-only and one-byte records.
private func fastPathRecordSize(_ random: inout SplitMix64) -> Int {
    let maximum = SealedRecordCodec.maximumPlaintext
    switch random.below(40) {
    case 0: return 0
    case 1: return 1
    case 2: return maximum
    case 3: return maximum - 1 - random.below(2)
    case 4..<10: return 1_000 + random.below(6_000)
    default: return random.below(300)
    }
}

/// `stream`'s wire after `mutations`: record-level ones (a length field set to `choice`'s value,
/// a record duplicated, two swapped, one dropped) on its records, then byte-level ones (a bit
/// flipped, the wire cut short, junk appended). The result starts at index 0.
private func fastPathMutate(_ stream: RecordStream, _ mutations: [FastPathMutation], choice: Int,
                            _ random: inout SplitMix64) -> Data {
    var pieces = stream.starts.indices.map { Data(stream.wire[stream.starts[$0]..<stream.end(of: $0)]) }
    for mutation in mutations where !pieces.isEmpty {
        let k = random.below(pieces.count)
        switch mutation {
        case .lengthField:
            let original = Int(pieces[k][0]) << 8 | Int(pieces[k][1])
            let lengths = [random.below(16), 16, 17, 65_535, 65_534, min(65_535, original + 1), max(0, original - 1),
                           random.below(65_536)]
            let length = lengths[choice % lengths.count]
            pieces[k][0] = UInt8(truncatingIfNeeded: length >> 8)
            pieces[k][1] = UInt8(truncatingIfNeeded: length)
        case .duplicate:
            let copy = pieces[k]
            pieces.insert(copy, at: random.below(pieces.count + 1))
        case .reorder:
            guard pieces.count >= 2 else { break }
            var other = random.below(pieces.count - 1)
            if other >= k { other += 1 }
            pieces.swapAt(k, other)
        case .drop:
            pieces.remove(at: k)
        default:
            break
        }
    }
    var wire = Data()
    for piece in pieces { wire.append(piece) }
    for mutation in mutations {
        switch mutation {
        case .bitFlip:
            guard !wire.isEmpty else { break }
            let position = random.below(wire.count)
            let bit = UInt8(1) << UInt8(random.below(8))
            wire[position] ^= bit
        case .truncate:
            guard !wire.isEmpty else { break }
            let keep = random.below(wire.count)
            wire = Data(wire.prefix(keep))
        case .trailingJunk:
            let count = 1 + random.below(40)
            var junk = Data(count: count)
            for index in 0..<count { junk[index] = UInt8(truncatingIfNeeded: random.next()) }
            wire.append(junk)
        default:
            break
        }
    }
    return wire
}

/// `bytes` as a read: a copy starting at index 0, or a slice of a larger buffer with junk bytes on
/// both sides (a start index other than zero, and memory around it the codec must not touch).
private func fastPathRead(_ bytes: Data, asSlice: Bool, junk: UInt8) -> Data {
    guard asSlice else { return Data(bytes) }
    let before = 1 + Int(junk % 23), after = 1 + Int(junk % 7)
    var outer = Data(repeating: junk, count: before)
    outer.append(bytes)
    outer.append(Data(repeating: ~junk, count: after))
    return outer[before..<(before + bytes.count)]
}

/// The radio under one end of a BLE data channel: takes chunks while it has room.
private final class FastPathReviewRadio {
    var room = Int.max
    private(set) var taken: [Data] = []
    private var unread = Data()
    /// Runs inside `write`, after the chunk is taken.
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

private struct FastPathChannelPair {
    let client: BluetoothDataChannel
    let clientRadio: FastPathReviewRadio
    let gateway: BluetoothDataChannel
    let gatewayRadio: FastPathReviewRadio
}

final class FastPathReviewTests: XCTestCase {
    // MARK: Differential fuzzing against the reference

    /// Four fixed seeds, 48 streams each, every mutation in turn: random record sizes (tag only, one
    /// byte, up to the largest record), bit flips, length fields set to 0-15, 16, 17, 65534, 65535,
    /// one more or less than the true length or anything, duplicated, swapped and dropped records,
    /// truncation and trailing junk, under bounds from 17 bytes to the default, delivered in reads
    /// of 0 bytes to the whole stream, half of them slices with junk around them. The codec and the
    /// reference agree at every read (records, error, the read it happens at, bytes held); only
    /// genuine records are ever delivered, in order; an intact stream is delivered whole unless the
    /// bound refuses it; a cut one delivers exactly its whole records and holds the rest.
    func testDifferentialFuzzAgainstTheReference() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xD1, session: 0x75)
        let defaultBound = 4 * 65_537
        let bounds = [defaultBound, defaultBound, 131_074, 65_537, 65_536, 2_048, 300, 64, 17]
        let kinds = FastPathMutation.allCases.count
        var seen = Set<String>()
        var intactDelivered = 0, sliceReads = 0, emptyReads = 0, failures = 0
        for seed: UInt64 in [0x7E57_0001, 0x7E57_0002, 0x7E57_0003, 0x7E57_0004] {
            var random = SplitMix64(seed: seed)
            for iteration in 0..<48 {
                let mutation = FastPathMutation(rawValue: iteration % kinds)!
                let context = "seed \(String(seed, radix: 16)), iteration \(iteration), \(mutation)"
                let sizes = (0..<(1 + random.below(8))).map { _ in fastPathRecordSize(&random) }
                let stream = try RecordStream(sizes, link: client, scale: 1 + random.below(7), step: random.below(256),
                                              offset: random.below(256))
                var mutations = [mutation]
                if mutation != .intact, mutation != .lengthField, random.below(4) == 0 {
                    mutations.append(FastPathMutation(rawValue: 1 + random.below(kinds - 1))!)
                }
                let wire = fastPathMutate(stream, mutations, choice: iteration / kinds, &random)
                let pickedBound = bounds[random.below(bounds.count)]
                let bound = (mutation == .intact && iteration % 16 == 0) || mutation == .lengthField ? defaultBound : pickedBound

                var codec = SealedRecordCodec(link: gateway, maximumBuffered: bound)
                var reference = ReferenceReader(link: gateway, bound: bound)
                var run = ReferenceRun()
                var style = random.below(5)
                if style == 0, wire.count > 3_000 { style = 1 }
                if style == 1, wire.count > 20_000 { style = 2 }
                var offset = 0
                var going = true
                while going, offset < wire.count {
                    var size: Int
                    switch style {
                    case 0: size = 1 + random.below(3)
                    case 1: size = 1 + random.below(64)
                    case 2: size = 1 + random.below(2_048)
                    case 3: size = 1 + random.below(140_000)
                    default: size = wire.count
                    }
                    if random.below(16) == 0 {
                        size = 0
                        emptyReads += 1
                    }
                    let end = min(offset + size, wire.count)
                    let asSlice = random.below(2) == 0
                    if asSlice { sliceReads += 1 }
                    let read = fastPathRead(wire[offset..<end], asSlice: asSlice, junk: UInt8(truncatingIfNeeded: random.next()))
                    offset = end
                    going = referenceRead(read, &codec, &reference, &run, context, file: #filePath, line: #line)
                }
                if going {
                    // An empty read at the end changes nothing.
                    _ = referenceRead(fastPathRead(Data(), asSlice: true, junk: 0x5C), &codec, &reference, &run, context,
                                      file: #filePath, line: #line)
                }

                XCTAssertEqual(run.delivered, Array(stream.plaintexts.prefix(run.delivered.count)),
                               "\(context): only genuine records, in order")
                if let error = run.error {
                    failures += 1
                    seen.insert("\(error)")
                    XCTAssertTrue([NoiseError.invalidMessage, .decryptFailed, .messageTooLarge].contains(error),
                                  "\(context): \(error)")
                }
                if mutations == [.intact] {
                    if run.error == nil {
                        XCTAssertEqual(run.delivered.count, stream.plaintexts.count, context)
                        XCTAssertEqual(codec.bufferedBytes, 0, context)
                        intactDelivered += 1
                    } else {
                        XCTAssertEqual(run.error, .messageTooLarge, "\(context): only the bound refuses an intact stream")
                    }
                } else if mutations == [.truncate] {
                    if run.error == nil {
                        let whole = stream.starts.indices.filter { stream.end(of: $0) <= wire.count }
                        XCTAssertEqual(run.delivered.count, whole.count, context)
                        XCTAssertEqual(codec.bufferedBytes, wire.count - (whole.last.map { stream.end(of: $0) } ?? 0), context)
                    } else {
                        XCTAssertEqual(run.error, .messageTooLarge, "\(context): only the bound refuses a cut stream")
                    }
                }
            }
        }
        XCTAssertTrue(seen.isSuperset(of: ["invalidMessage", "decryptFailed", "messageTooLarge"]), "errors seen: \(seen)")
        XCTAssertGreaterThan(intactDelivered, 0)
        XCTAssertGreaterThan(failures, 0)
        XCTAssertGreaterThan(sliceReads, 0)
        XCTAssertGreaterThan(emptyReads, 0)
    }

    // MARK: Record lengths and the bound

    /// Lengths 16 (tag only), 17 and 65535 (65537 bytes with the prefix) and 65534, each read whole
    /// or split after 1, 2, 3, 12 or 13 bytes or one short of the end, with an empty read between the
    /// pieces, as copies and as slices with junk around them: every record opens, and the codec holds
    /// exactly the bytes of the first piece until the second arrives.
    func testBoundaryRecordLengthsSplitAtEveryEdge() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xA1, session: 0x6E)
        let maximum = SealedRecordCodec.maximumPlaintext
        let stream = try RecordStream([0, 1, maximum, 0, 1, maximum - 1], link: client, scale: 3, step: 11)
        XCTAssertEqual(stream.starts.indices.map { stream.end(of: $0) - stream.starts[$0] }, [18, 19, 65_537, 18, 19, 65_536])
        for split in [0, 1, 2, 3, 12, 13, -1] {
            for asSlice in [false, true] {
                let label = "split \(split), slice \(asSlice)"
                var codec = SealedRecordCodec(link: gateway)
                for index in stream.starts.indices {
                    let record = stream.wire[stream.starts[index]..<stream.end(of: index)]
                    let cut = split < 0 ? record.count - 1 : min(split, record.count - 1)
                    if cut > 0 {
                        XCTAssertEqual(try codec.decode(fastPathRead(record.prefix(cut), asSlice: asSlice, junk: 0xA5)), [],
                                       "\(label), record \(index)")
                        XCTAssertEqual(codec.bufferedBytes, cut, "\(label), record \(index)")
                        XCTAssertEqual(try codec.decode(fastPathRead(Data(), asSlice: asSlice, junk: 0x5A)), [], label)
                        XCTAssertEqual(codec.bufferedBytes, cut, "\(label), record \(index)")
                    }
                    XCTAssertEqual(try codec.decode(fastPathRead(record.dropFirst(cut), asSlice: asSlice, junk: 0x3C)),
                                   [stream.plaintexts[index]], "\(label), record \(index)")
                    XCTAssertEqual(codec.bufferedBytes, 0, "\(label), record \(index)")
                }
            }
        }
    }

    /// The largest record (65537 bytes on the wire) under a bound of exactly 65537 opens whole and
    /// held one byte short; under 65536 it is refused with `messageTooLarge` both ways.
    func testBoundIsExactForTheLargestRecord() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xA5, session: 0x6F)
        let stream = try RecordStream([SealedRecordCodec.maximumPlaintext], link: client, scale: 5, step: 1)
        XCTAssertEqual(stream.wire.count, 65_537)

        var whole = SealedRecordCodec(link: gateway, maximumBuffered: 65_537)
        XCTAssertEqual(try whole.decode(stream.wire), stream.plaintexts)
        var held = SealedRecordCodec(link: gateway, maximumBuffered: 65_537)
        XCTAssertEqual(try held.decode(stream.wire.prefix(65_536)), [])
        XCTAssertEqual(held.bufferedBytes, 65_536)
        XCTAssertEqual(try held.decode(stream.wire.suffix(1)), stream.plaintexts)
        XCTAssertEqual(held.bufferedBytes, 0)

        var short = SealedRecordCodec(link: gateway, maximumBuffered: 65_536)
        XCTAssertThrowsError(try short.decode(stream.wire)) { XCTAssertEqual($0 as? NoiseError, .messageTooLarge) }
        var shortHeld = SealedRecordCodec(link: gateway, maximumBuffered: 65_536)
        XCTAssertEqual(try shortHeld.decode(stream.wire.prefix(65_536)), [])
        XCTAssertThrowsError(try shortHeld.decode(stream.wire.suffix(1))) {
            XCTAssertEqual($0 as? NoiseError, .messageTooLarge)
        }
        XCTAssertEqual(shortHeld.bufferedBytes, 0)
    }

    /// Lengths 0-15 can never open: refused as soon as both length bytes are present, whether they
    /// come in one read behind a genuine record (whose plaintext is then not returned either) or are
    /// split across reads (the genuine record before them is returned by its own read).
    func testLengthsBelowTheTagFailOnceBothBytesArrive() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xA9, session: 0x70)
        let genuine = try RecordStream([5], link: client, scale: 1, step: 0)
        for length in 0..<16 {
            let bad = Data([0, UInt8(length)]) + Data(repeating: 0xEE, count: 40)
            var together = SealedRecordCodec(link: gateway)
            XCTAssertThrowsError(try together.decode(genuine.wire + bad), "length \(length)") {
                XCTAssertEqual($0 as? NoiseError, .invalidMessage)
            }
            XCTAssertEqual(together.bufferedBytes, 0)
            XCTAssertThrowsError(try together.decode(genuine.wire)) { XCTAssertEqual($0 as? NoiseError, .wrongState) }

            var split = SealedRecordCodec(link: gateway)
            XCTAssertEqual(try split.decode(genuine.wire + bad.prefix(1)), genuine.plaintexts, "length \(length)")
            XCTAssertEqual(split.bufferedBytes, 1)
            XCTAssertThrowsError(try split.decode(bad[1..<2]), "length \(length)") {
                XCTAssertEqual($0 as? NoiseError, .invalidMessage)
            }
            XCTAssertEqual(split.bufferedBytes, 0)
        }
    }

    /// Garbage records of length 16, 17 and 65535 are held until complete, then fail the tag check
    /// (`decryptFailed`) and drop what was held; read whole they fail the same way.
    func testGarbageAtLengths16To65535FailsOnlyWhenComplete() throws {
        let (_, gateway) = try fixedUSBLinks(keys: 0xAD, session: 0x71)
        for length in [16, 17, 65_535] {
            let record = Data([UInt8(length >> 8), UInt8(length & 0xFF)])
                + Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 7) })
            var codec = SealedRecordCodec(link: gateway)
            XCTAssertEqual(try codec.decode(record.dropLast()), [], "length \(length)")
            XCTAssertEqual(codec.bufferedBytes, length + 1)
            XCTAssertThrowsError(try codec.decode(record.suffix(1)), "length \(length)") {
                XCTAssertEqual($0 as? NoiseError, .decryptFailed)
            }
            XCTAssertEqual(codec.bufferedBytes, 0)
            var whole = SealedRecordCodec(link: gateway)
            XCTAssertThrowsError(try whole.decode(record), "length \(length)") {
                XCTAssertEqual($0 as? NoiseError, .decryptFailed)
            }
        }
    }

    // MARK: Scratch reuse, failure and copies

    /// Short records after long ones, whole and split: the scratch keeps the long record's bytes past
    /// the short one, and the short one opens from exactly its own bytes (stale bytes inside the
    /// authenticated range would fail the tag). A record one byte short is held, not opened, though
    /// the scratch has a stale byte where its last byte goes; a forged short record fails.
    func testShortRecordsAfterLongOnesOpenFromExactlyTheirOwnBytes() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xB5, session: 0x72)
        let maximum = SealedRecordCodec.maximumPlaintext
        let stream = try RecordStream([maximum, 0, 1, 1_000, maximum, 17, 0], link: client, scale: 7, step: 3)
        func record(_ index: Int) -> Data { stream.wire[stream.starts[index]..<stream.end(of: index)] }

        var codec = SealedRecordCodec(link: gateway)
        XCTAssertEqual(try codec.decode(record(0)), [stream.plaintexts[0]])
        XCTAssertEqual(try codec.decode(record(1).dropLast()), [])
        XCTAssertEqual(codec.bufferedBytes, 17)
        XCTAssertEqual(try codec.decode(record(1).suffix(1) + record(2)), [stream.plaintexts[1], stream.plaintexts[2]])
        XCTAssertEqual(try codec.decode(record(3).prefix(500)), [])
        XCTAssertEqual(try codec.decode(record(3).dropFirst(500) + record(4).prefix(3)), [stream.plaintexts[3]])
        XCTAssertEqual(codec.bufferedBytes, 3)
        XCTAssertEqual(try codec.decode(record(4).dropFirst(3)), [stream.plaintexts[4]])

        var forged = Data(record(5))
        forged[forged.startIndex + 2 + 17] ^= 0x80  // the first tag byte
        var forgedCopy = codec
        XCTAssertThrowsError(try forgedCopy.decode(forged)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertEqual(try codec.decode(record(5) + record(6)), [stream.plaintexts[5], stream.plaintexts[6]])
        XCTAssertEqual(codec.bufferedBytes, 0)
    }

    /// A read that fails returns nothing, not even the genuine records it completed before the bad
    /// one, and the partial record held from the read before is dropped with it.
    func testAFailedReadReturnsNothingAndDropsTheHeldRecord() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xB9, session: 0x73)
        let stream = try RecordStream([10, 2_000, 30, 40], link: client, scale: 1, step: 9)
        var tampered = stream.wire
        tampered[stream.starts[2] + 5] ^= 0x10
        var codec = SealedRecordCodec(link: gateway)
        XCTAssertEqual(try codec.decode(tampered[..<(stream.starts[1] + 700)]), [stream.plaintexts[0]])
        XCTAssertEqual(codec.bufferedBytes, 700)
        XCTAssertThrowsError(try codec.decode(tampered[(stream.starts[1] + 700)...])) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(codec.bufferedBytes, 0)
        XCTAssertThrowsError(try codec.decode(stream.wire[stream.starts[3]...])) {
            XCTAssertEqual($0 as? NoiseError, .wrongState)
        }
    }

    /// Copies of a codec taken while it holds one length byte, both, three bytes or all but the last
    /// byte of a record: a copy fed a forged completion fails and drops only its own scratch; a copy
    /// left one byte short still holds; the original and a third copy each open the record and the
    /// next with their own counters; the short copy then completes it too.
    func testCopiesTakenAtEveryHeldStateStayIndependent() throws {
        let (client, gateway) = try fixedUSBLinks(keys: 0xBD, session: 0x74)
        let stream = try RecordStream([3_000, 20], link: client, scale: 1, step: 5)
        let first = stream.wire[stream.starts[0]..<stream.end(of: 0)]
        for held in [1, 2, 3, first.count - 1] {
            let label = "held \(held)"
            var codec = SealedRecordCodec(link: gateway)
            XCTAssertEqual(try codec.decode(first.prefix(held)), [], label)
            var forgedCopy = codec, shortCopy = codec, laterCopy = codec

            var forged = Data(first.dropFirst(held))
            forged[forged.count - 1] ^= 0x01  // the last tag byte
            XCTAssertThrowsError(try forgedCopy.decode(forged), label) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
            XCTAssertEqual(forgedCopy.bufferedBytes, 0, label)
            XCTAssertEqual(codec.bufferedBytes, held, label)

            XCTAssertEqual(try shortCopy.decode(first.dropFirst(held).dropLast()), [], label)
            XCTAssertEqual(shortCopy.bufferedBytes, first.count - 1, label)

            XCTAssertEqual(try codec.decode(first.dropFirst(held)), [stream.plaintexts[0]], label)
            XCTAssertEqual(try laterCopy.decode(stream.wire.dropFirst(held)), stream.plaintexts, label)
            XCTAssertEqual(try codec.decode(stream.wire[stream.starts[1]...]), [stream.plaintexts[1]], label)
            XCTAssertEqual(try shortCopy.decode(first.suffix(1)), [stream.plaintexts[0]], label)
            XCTAssertThrowsError(try forgedCopy.decode(Data()), label) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        }
    }

    // MARK: Nonce and counter

    /// The in-place open at fixed counters: at the wrong counter it is refused without advancing and
    /// the sealed bytes and what follows them are only read; at the right one the 12 bytes in front
    /// hold four zero bytes then the counter little-endian (computed here byte by byte, not with
    /// `CipherState.nonce`), the plaintext comes out and the counter advances by one; a tampered
    /// copy at the right counter is refused without advancing.
    func testInPlaceOpenWritesItsCounterAndAdvancesOnlyOnSuccess() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8(0x40 + $0) }))
        let counters: [UInt64] = [0, 1, 0xFF, 0x1_0000_0000, 0x0102_0304_0506_0708, UInt64.max - 1]
        for counter in counters {
            let label = "counter \(counter)"
            let plaintext = Data("counter \(counter)".utf8)
            var sender = CipherState(key: key, testingNonce: counter)
            let sealed = try sender.encrypt(associated: Data(), plaintext: plaintext)
            var expectedNonce = Data(count: 4)
            for byte in 0..<8 { expectedNonce.append(UInt8(truncatingIfNeeded: counter >> UInt64(8 * byte))) }
            let tail = Data(repeating: 0xDD, count: 7)
            var scratch = Data(repeating: 0xEE, count: 12) + sealed + tail

            let wrong: UInt64 = counter == 0 ? 1 : counter - 1
            var early = CipherState(key: key, testingNonce: wrong)
            XCTAssertThrowsError(try early.decrypt(associated: Data(), sealedAfterNonceIn: &scratch, count: sealed.count), label) {
                XCTAssertEqual($0 as? NoiseError, .decryptFailed)
            }
            XCTAssertEqual(early.nonce, wrong, label)
            XCTAssertEqual(Data(scratch.dropFirst(12)), sealed + tail, "\(label): the sealed bytes are only read")

            var tampered = scratch
            tampered[tampered.startIndex + 12] ^= 0x01
            var right = CipherState(key: key, testingNonce: counter)
            XCTAssertThrowsError(try right.decrypt(associated: Data(), sealedAfterNonceIn: &tampered, count: sealed.count), label) {
                XCTAssertEqual($0 as? NoiseError, .decryptFailed)
            }
            XCTAssertEqual(right.nonce, counter, label)
            XCTAssertEqual(try right.decrypt(associated: Data(), sealedAfterNonceIn: &scratch, count: sealed.count), plaintext, label)
            XCTAssertEqual(Data(scratch.prefix(12)), expectedNonce, label)
            XCTAssertEqual(right.nonce, counter + 1, label)
            XCTAssertEqual(Data(scratch.dropFirst(12)), sealed + tail, label)
        }
    }

    /// A receiver whose counter is spent (2^64 - 1) refuses any record with `nonceExhausted`, before
    /// its tag is checked, read whole or split after 1, 2 or 17 bytes, and the codec latches.
    func testExhaustedReceiverRefusesBeforeTheTag() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8(0x90 + $0) }))
        let link = NoiseTransport(sender: CipherState(key: key), receiver: CipherState(key: key, testingNonce: .max),
                                  handshakeHash: Data(repeating: 0, count: 32))
        let garbage = Data([0, 16]) + Data(repeating: 0x11, count: 16)
        for split in [0, 1, 2, 17] {
            var codec = SealedRecordCodec(link: link)
            if split > 0 { XCTAssertEqual(try codec.decode(garbage.prefix(split)), [], "split \(split)") }
            XCTAssertThrowsError(try codec.decode(garbage.dropFirst(split)), "split \(split)") {
                XCTAssertEqual($0 as? NoiseError, .nonceExhausted)
            }
            XCTAssertEqual(codec.bufferedBytes, 0)
            XCTAssertThrowsError(try codec.decode(Data())) { XCTAssertEqual($0 as? NoiseError, .wrongState) }
        }
    }

    // MARK: SecureStreamSession

    /// A send while the receive side holds part of a record (the session copies its codec to seal and
    /// writes it back) keeps the held bytes: cut after 1, 2 or 3 bytes, mid-record, at the record
    /// boundary or one byte short of the end, the rest still completes the plaintext, and the send
    /// arrives at the other end.
    func testSessionSendWhileHoldingAPartialRecordKeepsIt() throws {
        let mac = DeviceIdentity(privateKey: repeatedKey(0xE1)), phone = DeviceIdentity(privateKey: repeatedKey(0xE2))
        let hash = Data(repeating: 0x76, count: 32)
        var client = try streamClient(mac, to: phone, session: hash, .usb)
        var gateway = try streamGateway(phone, from: mac, session: hash, armed: .usb)
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        XCTAssertEqual(try client.receive(gateway.takeOutput()), [])
        XCTAssertEqual(try gateway.receive(client.takeOutput()), [])
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)

        let big = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 3 &+ 1) })
        for cut in [1, 2, 3, 40_000, 65_537, 65_538, 70_035] {
            try gateway.send(big)
            let down = gateway.takeOutput()
            XCTAssertEqual(down.count, 70_036)
            let before = try client.receive(down.prefix(cut))
            let answer = Data("answer at \(cut)".utf8)
            try client.send(answer)
            let after = try client.receive(down.dropFirst(cut))
            var joined = Data()
            for piece in before + after { joined.append(piece) }
            XCTAssertEqual(joined, big, "cut \(cut)")
            XCTAssertEqual(try gateway.receive(client.takeOutput()), [answer], "cut \(cut)")
        }
    }

    // MARK: BluetoothDataChannel re-entrancy

    /// Defect found by this review, fixed: a `receive` made from inside `write` (the radio handing
    /// the gateway's reply to the Mac, whose key confirmation comes straight back) made the session
    /// ready and reported it, and then the outer `receive`, which only answered message 1, reported
    /// it again, because it checked readiness after writing its output. `becameEstablished` is
    /// documented as true at most once per channel; it is now decided before the output is written.
    func testReceiveFromInsideWriteReportsReadinessOnce() throws {
        let mac = DeviceIdentity(privateKey: repeatedKey(0xC1)), phone = DeviceIdentity(privateKey: repeatedKey(0xC2))
        let hash = Data(repeating: 0x2D, count: 32)
        var clientSession = try streamClient(mac, to: phone, session: hash, .bluetooth)
        let radio = FastPathReviewRadio()
        let gateway = BluetoothDataChannel(session: try streamGateway(phone, from: mac, session: hash, armed: .bluetooth),
                                           write: radio.write)
        gateway.drain()
        var inner: [BluetoothDataChannel.Inbound] = []
        radio.onWrite = { [unowned gateway] reply in
            guard inner.isEmpty else { return }
            do {
                XCTAssertEqual(try clientSession.receive(reply), [])
                inner.append(try gateway.receive(clientSession.takeOutput()))
            } catch {
                XCTFail("inner read: \(error)")
            }
        }
        let messageOne = clientSession.takeOutput()
        let outer = try gateway.receive(messageOne)
        radio.onWrite = nil
        XCTAssertEqual(inner, [.init(records: [], becameEstablished: true)])
        XCTAssertEqual(outer, .init(records: [], becameEstablished: false), "readiness is reported once, by the read that made it")
        XCTAssertTrue(gateway.isEstablished)
        XCTAssertEqual(radio.taken.count, 1)
    }

    /// A backlog of 150 chunks drained with room in uneven steps (1, 7, 33, 2, 64 chunks), so the
    /// head passes the compaction point mid-backlog several times, while every write calls `drain()`
    /// again (which does nothing) and every fifth sends an answer: each chunk is written exactly
    /// once, in order, and the gateway reads every message and answer.
    func testReentrantSendsAndDrainsAcrossBacklogCompaction() throws {
        let pair = try fastPathChannelPair(keys: 0xC5)
        pair.clientRadio.room = 0
        let queued = (0..<150).map { Data("queued \($0)".utf8) }
        for message in queued { try pair.client.send(message) }
        let takenBefore = pair.clientRadio.taken.count
        var answers: [Data] = []
        var writes = 0
        pair.clientRadio.onWrite = { [unowned client = pair.client] _ in
            writes += 1
            client.drain()
            guard writes % 5 == 0, answers.count < 40 else { return }
            let answer = Data("answer \(answers.count)".utf8)
            answers.append(answer)
            do { try client.send(answer) } catch { XCTFail("send from inside write: \(error)") }
        }
        let steps = [1, 7, 33, 2, 64]
        var step = 0
        while pair.client.backlogBytes > 0, step < 1_000 {
            pair.clientRadio.room = steps[step % steps.count]
            step += 1
            pair.client.drain()
        }
        pair.clientRadio.onWrite = nil
        pair.clientRadio.room = .max
        XCTAssertEqual(pair.client.backlogBytes, 0)
        XCTAssertGreaterThan(answers.count, 0)
        XCTAssertEqual(writes, queued.count + answers.count, "no chunk written twice or lost")
        XCTAssertEqual(pair.clientRadio.taken.count - takenBefore, queued.count + answers.count)
        XCTAssertEqual(try fastPathPump(pair), queued + answers)
    }

    // MARK: Helpers

    private func fastPathChannelPair(keys: UInt8) throws -> FastPathChannelPair {
        let mac = DeviceIdentity(privateKey: repeatedKey(keys)), phone = DeviceIdentity(privateKey: repeatedKey(keys + 1))
        let hash = Data(repeating: keys, count: 32)
        let clientRadio = FastPathReviewRadio(), gatewayRadio = FastPathReviewRadio()
        let client = BluetoothDataChannel(session: try streamClient(mac, to: phone, session: hash, .bluetooth),
                                          write: clientRadio.write)
        let gateway = BluetoothDataChannel(session: try streamGateway(phone, from: mac, session: hash, armed: .bluetooth),
                                           write: gatewayRadio.write)
        client.drain()
        gateway.drain()
        let pair = FastPathChannelPair(client: client, clientRadio: clientRadio, gateway: gateway, gatewayRadio: gatewayRadio)
        _ = try fastPathPump(pair)
        XCTAssertTrue(client.isEstablished && gateway.isEstablished)
        return pair
    }

    /// Moves what each radio took to the other end until both are quiet; returns the records the
    /// gateway read.
    private func fastPathPump(_ pair: FastPathChannelPair) throws -> [Data] {
        var atGateway: [Data] = []
        for _ in 0..<64 {
            let up = pair.clientRadio.takeUnread(), down = pair.gatewayRadio.takeUnread()
            if up.isEmpty && down.isEmpty { return atGateway }
            if !up.isEmpty { atGateway += try pair.gateway.receive(up).records }
            if !down.isEmpty { _ = try pair.client.receive(down) }
        }
        XCTFail("the channels never went quiet")
        return atGateway
    }
}
