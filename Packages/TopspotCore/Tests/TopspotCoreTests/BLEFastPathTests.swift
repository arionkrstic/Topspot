import Foundation
import XCTest
import TopspotCore

// The BLE path pass (docs/EFFICIENCY.md, "BLE path pass"): one buffer per message on send, the
// reassembly buffer written in place, the outbox sized before framing. These tests compare the
// fast path with a straightforward reference written from the documented layout, so a
// change to bytes, boundaries, errors, order or credit counts fails them.

/// Draws come from `SplitMix64` (Support.swift); the reference layout and reassembler are
/// `bleRefFragments` and `BLERefReassembler` (BLETestReference.swift).
private extension SplitMix64 {
    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next()) }
}

/// `bytes` as a slice that does not start at index 0, as a link may deliver it.
private func bfpSlice(_ bytes: [UInt8], offset: Int) -> Data {
    bleRefSlice(bytes, offset: offset, fill: 0xA5, tail: [0x5A, 0x5A, 0x5A])
}

private func bfpWireLength(_ count: Int, write: Int) -> Int {
    bleRefFragments([UInt8](repeating: 0, count: count), channel: 1, id: 0, write: write).reduce(0) { $0 + $1.count }
}

final class BLEFastPathTests: XCTestCase {

    private let widths = [20, 21, 23, 64, 185, 244, 512]
    private let sizes = [0, 1, 10, 11, 14, 15, 16, 17, 18, 19, 33, 34, 35, 36, 100, 183, 184, 508, 509, 4_096, 5_000]

    func testFragmentBytesMatchTheReferenceLayout() throws {
        for write in widths {
            for size in sizes + (write == 20 || write == 512 ? [65_535] : []) {
                let bytes = [UInt8](patternBytes(size, seed: UInt8(truncatingIfNeeded: write)))
                let cases: [(BLEChannel, UInt8)] = [(.control, 0), (.data, 0x7F), (.data, 0xFF)]
                for (channel, id) in cases {
                    let expected = bleRefFragments(bytes, channel: channel.rawValue, id: id, write: write)
                    let label = "write \(write) size \(size) channel \(channel) id \(id)"
                    for message in [Data(bytes), bfpSlice(bytes, offset: 5)] {
                        let fragments = try BLEFragmenter.fragments(of: message, channel: channel, messageID: id,
                                                                    maximumWriteLength: write)
                        XCTAssertEqual(fragments.map { [UInt8]($0) }, expected, label)
                        XCTAssertEqual(fragments.first?.startIndex, 0, label)
                    }
                }
            }
        }
    }

    func testOutboxQueuesTheReferenceFragmentsAndCountsTheirBytes() throws {
        for write in widths {
            var outbox = BLEOutbox(maximumWriteLength: write, dataByteLimit: 200_000, controlByteLimit: 200_000)
            var control: [[UInt8]] = []
            var data: [[UInt8]] = []
            var messages = [0, 0]
            for (index, size) in sizes.enumerated() {
                let bytes = [UInt8](patternBytes(size, seed: UInt8(index)))
                let channel: BLEChannel = index % 3 == 0 ? .control : .data
                let slot = Int(channel.rawValue)
                XCTAssertTrue(try outbox.enqueue(bfpSlice(bytes, offset: index), on: channel))
                // Message IDs count messages per channel, from 0.
                let fragments = bleRefFragments(bytes, channel: channel.rawValue, id: UInt8(messages[slot]), write: write)
                messages[slot] += 1
                if channel == .control { control += fragments } else { data += fragments }
            }
            XCTAssertEqual(outbox.queuedControlBytes, control.reduce(0) { $0 + $1.count }, "write \(write)")
            XCTAssertEqual(outbox.queuedDataBytes, data.reduce(0) { $0 + $1.count }, "write \(write)")
            var taken: [[UInt8]] = []
            while let fragment = outbox.next() { taken.append([UInt8](fragment)) }
            XCTAssertEqual(taken, control + data, "control first, each channel in order, write \(write)")
            XCTAssertEqual(outbox.queuedControlBytes, 0)
            XCTAssertEqual(outbox.queuedDataBytes, 0)
            XCTAssertTrue(outbox.isEmpty)
        }
    }

    func testOutboxBoundIsExactAndARefusedMessageUsesNoID() throws {
        for write in [20, 185] {
            let message = patternBytes(300)
            let size = bfpWireLength(300, write: write)
            var tight = BLEOutbox(maximumWriteLength: write, dataByteLimit: size - 1)
            XCTAssertFalse(try tight.enqueue(message, on: .data), "one byte over the bound")
            XCTAssertTrue(tight.isEmpty)
            XCTAssertEqual(tight.queuedDataBytes, 0)
            XCTAssertTrue(try tight.enqueue(patternBytes(5), on: .data))
            let next = try XCTUnwrap(tight.next())
            XCTAssertEqual(next[next.startIndex + 1], 0, "the refused message took no ID")

            var exact = BLEOutbox(maximumWriteLength: write, dataByteLimit: size)
            XCTAssertTrue(try exact.enqueue(message, on: .data))
            XCTAssertEqual(exact.queuedDataBytes, size)
        }
        var narrow = BLEOutbox(maximumWriteLength: 19)
        XCTAssertThrowsError(try narrow.enqueue(patternBytes(70_000), on: .data)) {
            XCTAssertEqual($0 as? BLEFramingError, .writeLengthTooSmall(19), "the write length is checked first")
        }
        var wide = BLEOutbox(maximumWriteLength: 20, dataByteLimit: 1)
        XCTAssertThrowsError(try wide.enqueue(patternBytes(65_536), on: .data)) {
            XCTAssertEqual($0 as? BLEFramingError, .messageTooLarge(65_536), "size errors come before the bound")
        }
    }

    func testFragmentsAreIndependentValues() throws {
        let message = patternBytes(100)
        let fragments = try BLEFragmenter.fragments(of: message, channel: .data, messageID: 4, maximumWriteLength: 20)
        let expected = fragments.map { [UInt8]($0) }
        var changed = fragments[2]
        changed[changed.startIndex] ^= 0xFF
        changed[changed.endIndex - 1] ^= 0xFF
        XCTAssertNotEqual([UInt8](changed), expected[2])
        XCTAssertEqual(fragments.map { [UInt8]($0) }, expected, "writing one fragment changes no other")
        var reassembler = BLEReassembler()
        var output: (BLEChannel, Data)?
        for fragment in fragments { output = try reassembler.accept(fragment, now: 0) }
        XCTAssertEqual(output?.1, message)
    }

    /// Two channels' fragments interleaved at random, sometimes delivered as slices, sometimes
    /// damaged: every outcome and the buffered byte count match the reference after every step.
    func testReassemblyAcrossInterleavedChannelsMatchesTheReference() throws {
        var random = SplitMix64(seed: 0x0B1E_FA57)
        for trial in 0..<400 {
            let write = [20, 23, 40, 185][random.below(4)]
            let maximum = [64, 300, 4_097, 65_535][random.below(4)]
            var reassembler = BLEReassembler(maximumMessageLength: maximum, maximumAge: 5)
            var reference = BLERefReassembler(maximum: maximum, maximumAge: 5)
            var queues: [[[UInt8]]] = [[], []]
            for channel in BLEChannel.allCases {
                for index in 0..<(1 + random.below(4)) {
                    let size = [0, 1, 16, 17, 60, 300, 1_000][random.below(7)]
                    let bytes = (0..<size).map { _ in random.byte() }
                    queues[Int(channel.rawValue)] += bleRefFragments(bytes, channel: channel.rawValue, id: UInt8(index), write: write)
                }
            }
            var now: TimeInterval = 0
            var step = 0
            while !queues[0].isEmpty || !queues[1].isEmpty {
                let pick = queues[0].isEmpty ? 1 : queues[1].isEmpty ? 0 : random.below(2)
                var fragment = queues[pick].removeFirst()
                switch random.below(40) {
                case 0: fragment[1] ^= 1                                   // another message ID
                case 1: fragment[0] ^= 0x40                                // last bit flipped
                case 2: fragment[0] ^= 0x80                                // first bit flipped
                case 3: fragment = Array(fragment.prefix(random.below(5)))  // truncated header
                case 4: queues[pick].insert(fragment, at: 0)               // duplicated
                case 5: continue                                           // dropped
                case 6: fragment[0] = (fragment[0] & 0xC0) | 2             // unknown channel
                case 7: now += 6                                           // a partial ages out
                default: break
                }
                let label = "trial \(trial) step \(step)"
                let input = random.below(2) == 0 ? Data(fragment) : bfpSlice(fragment, offset: 1 + random.below(9))
                let actual = bleRefOutcome { try reassembler.accept(input, now: now) }
                let expected = reference.accept(fragment, now: now)
                XCTAssertEqual(actual, expected, label)
                XCTAssertEqual(reassembler.bufferedBytes, reference.buffered, label)
                step += 1
                now += 0.01
            }
            now += 6
            let dropped = reference.expire(now: now)
            XCTAssertEqual(reassembler.expire(now: now).map(\.rawValue), dropped, "trial \(trial)")
            XCTAssertEqual(reassembler.bufferedBytes, 0)
        }
    }

    /// The same traffic through one pair driven by `nextFragment()` and one by `peekFragment()`
    /// and `commitFragment(_:)`: the same fragments in the same order, the same metrics, and
    /// credit counts that match the reference arithmetic.
    func testCreditCountsAndFragmentsMatchAcrossBothPumps() throws {
        let configuration = BLEFlowConfiguration(maximumDataMessageLength: 300, receiveWindow: 900, sendBufferLimit: 2_000)
        for write in [20, 23, 185] {
            var random = SplitMix64(seed: UInt64(write))
            var pairs = [plaintextPair(configuration, writeLength: write), plaintextPair(configuration, writeLength: write)]
            var streams: [[[UInt8]]] = [[], []]
            var delivered: [[UInt8]] = [[], []]
            var sent: [UInt8] = []
            var expectedDataWire = 0
            var grantsSeen = [0, 0]
            for round in 0..<60 {
                let size = 1 + random.below(300)
                let bytes = (0..<size).map { _ in random.byte() }
                let stream = round % 5 == 4
                for index in 0..<2 {
                    let accepted = try stream ? pairs[index].0.enqueueDataStream(Data(bytes), now: 0)
                                              : pairs[index].0.enqueueData(bfpSlice(bytes, offset: 2), now: 0)
                    XCTAssertTrue(accepted, "write \(write) round \(round)")
                }
                sent += bytes
                expectedDataWire += bfpWireLength(size, write: write)
                if round % 7 == 3 { for index in 0..<2 { XCTAssertTrue(try pairs[index].0.sendControl(Data([UInt8(round)]))) } }
                // At least one largest message's fragments a round, so the send buffer never fills.
                let budget = 20 + random.below(40)
                for index in 0..<2 {
                    var moved = 0
                    while moved < budget || round == 59 {
                        let fragment: Data
                        if index == 0 {
                            guard let next = pairs[0].0.nextFragment() else { break }
                            fragment = next
                        } else {
                            guard let head = pairs[1].0.peekFragment() else { break }
                            XCTAssertFalse(pairs[1].0.commitFragment(Data(head.dropLast()) + Data([~head[head.endIndex - 1]])),
                                           "different bytes are not committed")
                            XCTAssertTrue(pairs[1].0.commitFragment(Data([UInt8](head))), "equal bytes in other storage are")
                            fragment = head
                        }
                        streams[index].append([UInt8](fragment))
                        _ = try pairs[index].1.receive(fragment, now: 0)
                        while let data = pairs[index].1.readData() { delivered[index] += data }
                        while let grant = pairs[index].1.nextFragment() {
                            grantsSeen[index] += 1
                            XCTAssertEqual(grant.count, bfpWireLength(BLECreditGrant.encodedLength, write: write))
                            _ = try pairs[index].0.receive(grant, now: 0)
                        }
                        moved += 1
                    }
                }
            }
            XCTAssertEqual(streams[0], streams[1], "write \(write): both pumps send the same fragments")
            XCTAssertEqual(delivered[0], sent, "write \(write)")
            XCTAssertEqual(delivered[1], sent, "write \(write)")
            for index in 0..<2 {
                let sender = pairs[index].0.metrics(now: 0)
                let receiver = pairs[index].1.metrics(now: 0)
                XCTAssertEqual(sender.dataBytesSent, UInt64(sent.count))
                XCTAssertEqual(receiver.dataBytesReceived, UInt64(sent.count))
                XCTAssertEqual(sender.queuedDataBytes, 0)
                XCTAssertEqual(receiver.unreadDataBytes, 0)
                // Everything read: the receiver's last grant is all it read plus its window.
                XCTAssertEqual(sender.availableCredit, UInt64(configuration.receiveWindow), "write \(write)")
                // Every fragment the receiver sent was one plaintext grant, its initial one included.
                XCTAssertEqual(receiver.grantsSent, grantsSeen[index])
                XCTAssertEqual(sender.grantsReceived, grantsSeen[index])
                XCTAssertEqual(sender.controlBytesReceived, receiver.controlBytesSent)
                XCTAssertEqual(receiver.controlBytesReceived, sender.controlBytesSent)
                let dataWire = streams[index].filter { $0[0] & 0x3F == BLEChannel.data.rawValue }.reduce(0) { $0 + $1.count }
                XCTAssertEqual(dataWire, expectedDataWire, "write \(write): data fragments are the reference's size")
            }
            XCTAssertEqual(pairs[0].0.metrics(now: 0), pairs[1].0.metrics(now: 0))
            XCTAssertEqual(pairs[0].1.metrics(now: 0), pairs[1].1.metrics(now: 0))
        }
    }
}
