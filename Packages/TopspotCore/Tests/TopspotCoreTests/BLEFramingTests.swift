import Foundation
import XCTest
import TopspotCore

final class BLEFramingTests: XCTestCase {

    private func payload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    func testRoundTripAcrossWriteLengthsAndSizes() throws {
        for writeLength in [20, 23, 185, 244, 512] {
            for size in [0, 1, 15, 16, 17, 18, 100, 5_000, 65_535] {
                let message = payload(size)
                let fragments = try BLEFragmenter.fragments(of: message, channel: .data, messageID: 3,
                                                            maximumWriteLength: writeLength)
                XCTAssertTrue(fragments.allSatisfy { $0.count <= writeLength }, "write \(writeLength) size \(size)")
                var reassembler = BLEReassembler(maximumMessageLength: 65_535)
                var output: (BLEChannel, Data)?
                for (index, fragment) in fragments.enumerated() {
                    output = try reassembler.accept(fragment, now: 0)
                    if index < fragments.count - 1 { XCTAssertNil(output) }
                }
                XCTAssertEqual(output?.0, .data)
                XCTAssertEqual(output?.1, message, "write \(writeLength) size \(size)")
                XCTAssertEqual(reassembler.bufferedBytes, 0)
            }
        }
    }

    func testFragmentCountMatchesHeaderOverhead() throws {
        // 20-byte writes: first carries 16 payload bytes, later ones 18.
        XCTAssertEqual(try BLEFragmenter.fragments(of: payload(16), channel: .control, messageID: 0, maximumWriteLength: 20).count, 1)
        XCTAssertEqual(try BLEFragmenter.fragments(of: payload(17), channel: .control, messageID: 0, maximumWriteLength: 20).count, 2)
        XCTAssertEqual(try BLEFragmenter.fragments(of: payload(34), channel: .control, messageID: 0, maximumWriteLength: 20).count, 2)
        XCTAssertEqual(try BLEFragmenter.fragments(of: payload(35), channel: .control, messageID: 0, maximumWriteLength: 20).count, 3)
    }

    func testRejectsUnusableWriteLengthAndOversizeMessages() {
        XCTAssertThrowsError(try BLEFragmenter.fragments(of: payload(1), channel: .data, messageID: 0, maximumWriteLength: 19)) {
            XCTAssertEqual($0 as? BLEFramingError, .writeLengthTooSmall(19))
        }
        XCTAssertThrowsError(try BLEFragmenter.fragments(of: payload(65_536), channel: .data, messageID: 0, maximumWriteLength: 512)) {
            XCTAssertEqual($0 as? BLEFramingError, .messageTooLarge(65_536))
        }
    }

    func testControlCanInterleaveWithDataFragments() throws {
        let big = payload(300)
        let small = payload(10)
        let data = try BLEFragmenter.fragments(of: big, channel: .data, messageID: 1, maximumWriteLength: 20)
        let control = try BLEFragmenter.fragments(of: small, channel: .control, messageID: 9, maximumWriteLength: 20)
        var reassembler = BLEReassembler()
        XCTAssertNil(try reassembler.accept(data[0], now: 0))
        let controlResult = try reassembler.accept(control[0], now: 0)
        XCTAssertEqual(controlResult?.0, .control)
        XCTAssertEqual(controlResult?.1, small)
        var last: (BLEChannel, Data)?
        for fragment in data.dropFirst() { last = try reassembler.accept(fragment, now: 0) }
        XCTAssertEqual(last?.1, big)
    }

    func testMalformedSequencesAreRejectedAndDropped() throws {
        let fragments = try BLEFragmenter.fragments(of: payload(100), channel: .data, messageID: 4, maximumWriteLength: 20)
        var reassembler = BLEReassembler()

        XCTAssertThrowsError(try reassembler.accept(fragments[1], now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .continuationWithoutStart(.data))
        }
        XCTAssertThrowsError(try reassembler.accept(Data([0xC0]), now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .emptyFragment)
        }
        XCTAssertThrowsError(try reassembler.accept(Data([0xC5, 0, 0, 0]), now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .unknownChannel(5))
        }

        // A continuation from another message drops the partial one.
        _ = try reassembler.accept(fragments[0], now: 0)
        var foreign = fragments[1]
        foreign[foreign.startIndex + 1] = 5
        XCTAssertThrowsError(try reassembler.accept(foreign, now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .interleavedMessage(.data))
        }
        XCTAssertEqual(reassembler.bufferedBytes, 0)

        // A last fragment before the declared length is reached.
        _ = try reassembler.accept(fragments[0], now: 0)
        var early = fragments[1]
        early[early.startIndex] |= 0x40
        XCTAssertThrowsError(try reassembler.accept(early, now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .lengthMismatch(.data))
        }
        XCTAssertEqual(reassembler.bufferedBytes, 0)
    }

    /// Framing carries no authentication of its own (docs/SECURITY.md gap 2): a continuation
    /// injected with the right message ID cannot be told apart here. It can only fail the
    /// message or complete one of exactly the declared length, whose content the authenticated
    /// layer above then refuses; the partial message never grows past its declared length.
    func testInjectedContinuationFailsOrCorruptsButNeverGrows() throws {
        let genuine = payload(100)
        let fragments = try BLEFragmenter.fragments(of: genuine, channel: .data, messageID: 9, maximumWriteLength: 20)
        let forged = Data([BLEChannel.data.rawValue, 9]) + Data(repeating: 0xEE, count: 18)
        for position in 1..<fragments.count {
            var reassembler = BLEReassembler()
            var result: Data?
            var failed = false
            for fragment in Array(fragments[..<position]) + [forged] + Array(fragments[position...]) {
                do {
                    if case (_, let message)? = try reassembler.accept(fragment, now: 0) {
                        result = message
                        break
                    }
                } catch {
                    failed = true
                    break
                }
                XCTAssertLessThanOrEqual(reassembler.bufferedBytes, genuine.count, "position \(position)")
            }
            if let result {
                XCTAssertEqual(result.count, genuine.count, "position \(position)")
                XCTAssertNotEqual(result, genuine, "position \(position)")
            } else {
                XCTAssertTrue(failed, "position \(position)")
            }
            XCTAssertEqual(reassembler.bufferedBytes, 0, "position \(position): nothing is left behind")
        }
    }

    func testDeclaredLengthIsBoundedBeforeBuffering() {
        var reassembler = BLEReassembler(maximumMessageLength: 1_000)
        XCTAssertThrowsError(try reassembler.accept(Data([0x81, 0, 0x03, 0xE9, 1, 2]), now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .messageTooLarge(1_001))
        }
        XCTAssertEqual(reassembler.bufferedBytes, 0)
    }

    func testStalePartialMessagesExpire() throws {
        let fragments = try BLEFragmenter.fragments(of: payload(100), channel: .data, messageID: 2, maximumWriteLength: 20)
        var reassembler = BLEReassembler(maximumAge: 10)
        _ = try reassembler.accept(fragments[0], now: 0)
        XCTAssertGreaterThan(reassembler.bufferedBytes, 0)
        XCTAssertEqual(reassembler.expire(now: 10), [])
        XCTAssertEqual(reassembler.expire(now: 10.1), [.data])
        XCTAssertEqual(reassembler.bufferedBytes, 0)
        XCTAssertThrowsError(try reassembler.accept(fragments[1], now: 10.2))
    }

    func testOutboxSendsControlFirstAndAppliesBackpressure() throws {
        var outbox = BLEOutbox(maximumWriteLength: 20, dataByteLimit: 100)
        XCTAssertTrue(try outbox.enqueue(payload(60), on: .data))
        XCTAssertFalse(try outbox.enqueue(payload(60), on: .data), "over the data bound")
        let queued = outbox.queuedDataBytes
        XCTAssertTrue(try outbox.enqueue(payload(5), on: .control))

        var reassembler = BLEReassembler()
        let first = try XCTUnwrap(outbox.next())
        XCTAssertEqual(try reassembler.accept(first, now: 0)?.0, .control)
        var delivered: Data?
        while let fragment = outbox.next() {
            if case let (channel, message)? = try reassembler.accept(fragment, now: 0) {
                XCTAssertEqual(channel, .data)
                delivered = message
            }
        }
        XCTAssertEqual(delivered, payload(60))
        XCTAssertEqual(outbox.queuedDataBytes, 0)
        XCTAssertGreaterThan(queued, 60)
        XCTAssertTrue(outbox.isEmpty)
    }

    func testPeekDoesNotConsume() throws {
        var outbox = BLEOutbox(maximumWriteLength: 20)
        XCTAssertNil(outbox.peek())
        try outbox.enqueue(payload(3), on: .data)
        try outbox.enqueue(payload(3), on: .control)
        let peeked = outbox.peek()
        XCTAssertEqual(peeked, outbox.next(), "a refused write can be retried with the same fragment")
        XCTAssertEqual(peeked?.first.map { $0 & 0x3F }, BLEChannel.control.rawValue)
    }

    func testDiscardDataKeepsControl() throws {
        var outbox = BLEOutbox(maximumWriteLength: 20)
        try outbox.enqueue(payload(500), on: .data)
        try outbox.enqueue(payload(3), on: .control)
        outbox.discardData()
        XCTAssertEqual(outbox.queuedDataBytes, 0)
        XCTAssertNotNil(outbox.next())
        XCTAssertNil(outbox.next())
    }
}
