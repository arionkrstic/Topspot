import Foundation
import XCTest
import TopspotCore

// The BLE receive pass (docs/EFFICIENCY.md, "BLE path pass", #43 on): the reassembler reads each
// fragment from one buffer pointer, keeps its partials in place, and the flow endpoint expires
// without building arrays. These tests pin every outcome, error and `bufferedBytes` after every
// fragment against a reference written here from the documented rules, including expiry at the
// exact boundary (`now - startedAt > maximumAge`: equal is kept) and interleaved channels.

/// Small deterministic generator (xorshift64*).
private struct BRPRandom {
    var state: UInt64
    init(_ seed: UInt64) { state = seed | 1 }
    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next() >> 17) }
    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in byte() } }
}

/// The documented layout: `[flags][id]`, `[length:2]` big-endian on the first fragment, then
/// payload up to the write length; flags 0x80 first, 0x40 last, low six bits the channel.
private func brpFragments(_ message: [UInt8], channel: UInt8, id: UInt8, write: Int) -> [[UInt8]] {
    var result: [[UInt8]] = []
    var offset = 0
    repeat {
        let first = offset == 0
        var fragment: [UInt8] = first ? [channel | 0x80, id, UInt8(message.count >> 8), UInt8(message.count & 0xFF)]
                                      : [channel, id]
        let end = min(message.count, offset + write - fragment.count)
        fragment.append(contentsOf: message[offset..<end])
        if end == message.count { fragment[0] |= 0x40 }
        result.append(fragment)
        offset = end
    } while offset < message.count
    return result
}

/// `bytes` inside a larger buffer, so the fragment does not start at index 0.
private func brpSlice(_ bytes: [UInt8], offset: Int) -> Data {
    let backing = Data(repeating: 0xEE, count: offset) + Data(bytes) + Data(repeating: 0x11, count: 5)
    return backing[offset..<(offset + bytes.count)]
}

private enum BRPOutcome: Equatable {
    case pending
    case message(UInt8, [UInt8])
    case failed(BLEFramingError)
}

/// Reassembly as specified, one channel key at a time, written without any of the fast path's
/// structure: a list of partials searched by key, each payload kept as an array.
private struct BRPReference {
    struct Partial { var key: UInt8; var id: UInt8; var expected: Int; var bytes: [UInt8]; var started: TimeInterval }
    let maximum: Int
    let maximumAge: TimeInterval
    var partials: [Partial] = []

    init(maximum: Int, maximumAge: TimeInterval) {
        self.maximum = min(maximum, 65_535)
        self.maximumAge = maximumAge
    }

    var buffered: Int { partials.reduce(0) { $0 + $1.bytes.count } }

    mutating func drop(_ key: UInt8) { partials.removeAll { $0.key == key } }

    /// Channel keys dropped, in raw value order.
    mutating func expire(now: TimeInterval) -> [UInt8] {
        let old = partials.filter { now - $0.started > maximumAge }.map(\.key).sorted()
        for key in old { drop(key) }
        return old
    }

    mutating func accept(_ fragment: [UInt8], now: TimeInterval, expiring: Bool = true) -> BRPOutcome {
        if expiring { _ = expire(now: now) }
        if fragment.count < 2 { return .failed(.emptyFragment) }
        let key = fragment[0] & 0x3F
        guard key <= 1, let channel = BLEChannel(rawValue: key) else { return .failed(.unknownChannel(key)) }
        let first = fragment[0] & 0x80 != 0, last = fragment[0] & 0x40 != 0
        let existing = partials.firstIndex { $0.key == key }
        if first {
            if fragment.count < 4 { drop(key); return .failed(.emptyFragment) }
            if existing != nil { drop(key); return .failed(.interleavedMessage(channel)) }
            let expected = Int(fragment[2]) * 256 + Int(fragment[3])
            if expected > maximum { return .failed(.messageTooLarge(expected)) }
            let payload = Array(fragment.dropFirst(4))
            if payload.count > expected { return .failed(.lengthMismatch(channel)) }
            if last { return payload.count == expected ? .message(key, payload) : .failed(.lengthMismatch(channel)) }
            partials.append(Partial(key: key, id: fragment[1], expected: expected, bytes: payload, started: now))
            return .pending
        }
        guard let index = existing else { return .failed(.continuationWithoutStart(channel)) }
        var partial = partials.remove(at: index)
        if partial.id != fragment[1] { return .failed(.interleavedMessage(channel)) }
        partial.bytes += fragment.dropFirst(2)
        if partial.bytes.count > partial.expected { return .failed(.lengthMismatch(channel)) }
        if last { return partial.bytes.count == partial.expected ? .message(key, partial.bytes) : .failed(.lengthMismatch(channel)) }
        partials.append(partial)
        return .pending
    }
}

private func brpOutcome(_ body: () throws -> (BLEChannel, Data)?) -> BRPOutcome {
    do {
        guard case let (channel, data)? = try body() else { return .pending }
        XCTAssertEqual(data.startIndex, 0, "a message has its own storage from index 0")
        return .message(channel.rawValue, [UInt8](data))
    } catch let error as BLEFramingError {
        return .failed(error)
    } catch {
        XCTFail("unexpected error \(error)")
        return .pending
    }
}

final class BLEReceivePathTests: XCTestCase {

    /// Both channels interleaved at random, as arrays and as slices, with damaged, dropped and
    /// duplicated fragments, clock steps landing exactly on the expiry boundary and one ulp past
    /// it, and `expire(now:)` called on its own: every outcome, every expiry list and
    /// `bufferedBytes` match the reference after every step.
    func testReassemblerMatchesTheReferenceAtEveryStep() {
        var random = BRPRandom(0x5EC0_4ECE)
        for trial in 0..<500 {
            let write = [20, 21, 37, 185, 512][random.below(5)]
            let maximum = [0, 30, 250, 4_096, 65_535][random.below(5)]
            let age: TimeInterval = [0, 0.5, 2, 10][random.below(4)]
            var reassembler = BLEReassembler(maximumMessageLength: maximum, maximumAge: age)
            var reference = BRPReference(maximum: maximum, maximumAge: age)
            var queues: [[[UInt8]]] = [[], []]
            for channel in 0..<2 {
                for index in 0..<(1 + random.below(5)) {
                    let size = [0, 1, 2, 14, 15, 16, 17, 18, 30, 31, 250, 251, 900][random.below(13)]
                    queues[channel] += brpFragments(random.bytes(size), channel: UInt8(channel), id: UInt8(index &* 37), write: write)
                }
            }
            var now: TimeInterval = 100
            var step = 0
            while !queues[0].isEmpty || !queues[1].isEmpty {
                let pick = queues[0].isEmpty ? 1 : queues[1].isEmpty ? 0 : random.below(2)
                var fragment = queues[pick].removeFirst()
                switch random.below(48) {
                case 0: fragment[1] &+= 1                                         // another message ID
                case 1: fragment[0] ^= 0x40                                       // last bit flipped
                case 2: fragment[0] ^= 0x80                                       // first bit flipped
                case 3: fragment = Array(fragment.prefix(random.below(4)))        // short header
                case 4: queues[pick].insert(fragment, at: 0)                      // duplicated
                case 5: continue                                                  // dropped
                case 6: fragment[0] = (fragment[0] & 0xC0) | UInt8(2 + random.below(62))  // unknown channel
                case 7: fragment.append(random.byte())                            // one byte too many
                case 8: if fragment.count > 4 { fragment.removeLast() }           // one byte short
                default: break
                }
                // Time: usually a small step; sometimes exactly the age of the oldest partial,
                // or one ulp more, so the boundary itself is exercised.
                switch random.below(12) {
                case 0:
                    if let oldest = reference.partials.map(\.started).min() { now = oldest + age }
                case 1:
                    if let oldest = reference.partials.map(\.started).min() { now = (oldest + age).nextUp }
                case 2:
                    let dropped = reference.expire(now: now)
                    XCTAssertEqual(reassembler.expire(now: now).map(\.rawValue), dropped, "trial \(trial) step \(step) expire")
                default:
                    now += [0, 0.125, 0.25][random.below(3)]
                }
                let label = "trial \(trial) step \(step) write \(write) maximum \(maximum) age \(age)"
                let input = random.below(3) == 0 ? Data(fragment) : brpSlice(fragment, offset: 1 + random.below(20))
                let actual = brpOutcome { try reassembler.accept(input, now: now) }
                XCTAssertEqual(actual, reference.accept(fragment, now: now), label)
                XCTAssertEqual(reassembler.bufferedBytes, reference.buffered, label)
                step += 1
            }
            now += age + 1
            XCTAssertEqual(reassembler.expire(now: now).map(\.rawValue), reference.expire(now: now), "trial \(trial)")
            XCTAssertEqual(reassembler.bufferedBytes, 0, "trial \(trial)")
        }
    }

    /// `now - startedAt > maximumAge`: a partial exactly `maximumAge` old is kept and completes;
    /// one ulp older it is dropped, and the next continuation has no start. Each channel ages on
    /// its own, and both dropped together come back in raw value order.
    func testExpiryIsExactAtTheBoundaryPerChannel() throws {
        let control = brpFragments([UInt8](repeating: 7, count: 40), channel: 0, id: 1, write: 20)
        let data = brpFragments([UInt8](repeating: 9, count: 40), channel: 1, id: 2, write: 20)
        XCTAssertEqual(control.count, 3)

        var kept = BLEReassembler(maximumAge: 5)
        XCTAssertNil(try kept.accept(Data(control[0]), now: 10))
        XCTAssertNil(try kept.accept(Data(data[0]), now: 12))
        XCTAssertEqual(kept.bufferedBytes, 32)
        XCTAssertEqual(kept.expire(now: 15), [])
        XCTAssertNil(try kept.accept(Data(control[1]), now: 15))
        XCTAssertEqual(try kept.accept(Data(control[2]), now: 15)?.1, Data(repeating: 7, count: 40))
        XCTAssertEqual(kept.bufferedBytes, 16)
        // The data partial started at 12: kept at 17 exactly, dropped one ulp later.
        XCTAssertEqual(kept.expire(now: 17), [])
        XCTAssertEqual(kept.expire(now: (17.0).nextUp), [.data])
        XCTAssertEqual(kept.bufferedBytes, 0)
        XCTAssertThrowsError(try kept.accept(Data(data[1]), now: 17)) {
            XCTAssertEqual($0 as? BLEFramingError, .continuationWithoutStart(.data))
        }

        var both = BLEReassembler(maximumAge: 5)
        XCTAssertNil(try both.accept(brpSlice(data[0], offset: 3), now: 1))
        XCTAssertNil(try both.accept(brpSlice(control[0], offset: 3), now: 1))
        XCTAssertEqual(both.expire(now: 6), [])
        XCTAssertEqual(both.expire(now: (6.0).nextUp), [.control, .data])

        // `accept` expires first: one ulp late, the continuation finds no start.
        var late = BLEReassembler(maximumAge: 5)
        XCTAssertNil(try late.accept(Data(control[0]), now: 10))
        XCTAssertThrowsError(try late.accept(Data(control[1]), now: (15.0).nextUp)) {
            XCTAssertEqual($0 as? BLEFramingError, .continuationWithoutStart(.control))
        }

        // The formula's edge cases: a clock that goes back, an infinite age and a NaN start
        // never expire; a zero age expires anything strictly later.
        var odd = BLEReassembler(maximumAge: 0)
        XCTAssertNil(try odd.accept(Data(control[0]), now: 10))
        XCTAssertEqual(odd.expire(now: 10), [])
        XCTAssertEqual(odd.expire(now: 9), [])
        XCTAssertEqual(odd.expire(now: (10.0).nextUp), [.control])
        var forever = BLEReassembler(maximumAge: .infinity)
        XCTAssertNil(try forever.accept(Data(control[0]), now: 0))
        XCTAssertEqual(forever.expire(now: 1e300), [])
        var unknown = BLEReassembler(maximumAge: 1)
        XCTAssertNil(try unknown.accept(Data(control[0]), now: .nan))
        XCTAssertEqual(unknown.expire(now: 1e9), [])
        XCTAssertEqual(unknown.bufferedBytes, 16)
    }

    /// Every error after a partial exists drops that channel's partial and leaves the other's.
    func testErrorsDropOnlyTheirChannelsPartial() throws {
        let controlBytes: [UInt8] = (0..<60).map { UInt8($0) }
        let control = brpFragments(controlBytes, channel: 0, id: 4, write: 20)
        let data = brpFragments((100..<160).map { UInt8($0) }, channel: 1, id: 5, write: 20)
        XCTAssertEqual(data.map(\.count), [20, 20, 20, 10])
        var otherID = data[1]; otherID[1] = 6
        var short = data[1]; short[0] |= 0x40              // last, but 26 bytes short of 60
        var overflow = data[3]; overflow += [1, 2, 3]        // the last fragment, 3 bytes too many
        let cases: [([UInt8], BLEFramingError)] = [
            (otherID, .interleavedMessage(.data)),
            (short, .lengthMismatch(.data)),
            ([data[0][0], 5], .emptyFragment),               // a first fragment without its length
            (data[0], .interleavedMessage(.data)),            // a second start
        ]
        for (index, (bad, error)) in cases.enumerated() {
            var reassembler = BLEReassembler()
            XCTAssertNil(try reassembler.accept(Data(control[0]), now: 0))
            XCTAssertNil(try reassembler.accept(Data(data[0]), now: 0))
            XCTAssertEqual(reassembler.bufferedBytes, 32)
            XCTAssertThrowsError(try reassembler.accept(brpSlice(bad, offset: 7), now: 0), "case \(index)") {
                XCTAssertEqual($0 as? BLEFramingError, error, "case \(index)")
            }
            XCTAssertEqual(reassembler.bufferedBytes, 16, "case \(index): the control partial stays")
            XCTAssertThrowsError(try reassembler.accept(Data(data[1]), now: 0)) {
                XCTAssertEqual($0 as? BLEFramingError, .continuationWithoutStart(.data), "case \(index)")
            }
            for fragment in control.dropFirst().dropLast() { XCTAssertNil(try reassembler.accept(Data(fragment), now: 0)) }
            XCTAssertEqual(try reassembler.accept(Data(control[control.count - 1]), now: 0)?.1, Data(controlBytes), "case \(index)")
        }
        var reassembler = BLEReassembler()
        for fragment in data.dropLast() { XCTAssertNil(try reassembler.accept(Data(fragment), now: 0)) }
        XCTAssertEqual(reassembler.bufferedBytes, 52)
        XCTAssertThrowsError(try reassembler.accept(Data(overflow), now: 0)) {
            XCTAssertEqual($0 as? BLEFramingError, .lengthMismatch(.data))
        }
        XCTAssertEqual(reassembler.bufferedBytes, 0)
    }

    /// A reassembler is a value: a copy taken mid-message completes on its own, and neither the
    /// copy's continuation nor a returned message changes the other.
    func testCopiesReassembleIndependently() throws {
        let first = brpFragments([UInt8](repeating: 1, count: 50), channel: 1, id: 9, write: 20)
        let second = brpFragments([UInt8](repeating: 2, count: 50), channel: 1, id: 9, write: 20)
        XCTAssertEqual(first.count, 3)
        var original = BLEReassembler()
        XCTAssertNil(try original.accept(Data(first[0]), now: 0))
        var copy = original
        XCTAssertNil(try original.accept(Data(first[1]), now: 0))
        XCTAssertEqual(copy.bufferedBytes, 16, "the copy did not see the original's continuation")
        XCTAssertNil(try copy.accept(Data(second[1]), now: 0))
        var copied = try XCTUnwrap(try copy.accept(Data(second[2]), now: 0)).1
        let kept = try XCTUnwrap(try original.accept(Data(first[2]), now: 0)).1
        XCTAssertEqual([UInt8](copied), [UInt8](repeating: 1, count: 16) + [UInt8](repeating: 2, count: 34))
        XCTAssertEqual(kept, Data(repeating: 1, count: 50))
        copied[0] = 0xFF
        XCTAssertEqual(kept, Data(repeating: 1, count: 50), "a returned message shares nothing")
        XCTAssertEqual(original.bufferedBytes, 0)
        XCTAssertEqual(copy.bufferedBytes, 0)
    }

    /// The flow endpoint's receive path against the reference: control and data messages
    /// interleaved at random, as arrays and slices, with damage and clock steps onto and past the
    /// expiry boundary. Before a fragment both channels expire (control silently, data with
    /// `partialDataExpired`); then the fragment is reassembled, and a complete message is an
    /// application control message or a data message. The first error fails the endpoint with
    /// the same error, and every later receive throws it. Control bytes count every fragment on
    /// the control channel, also one that fails.
    func testFlowReceiveMatchesTheReference() throws {
        var random = BRPRandom(0xF10C_0DE5)
        let configuration = BLEFlowConfiguration(maximumDataMessageLength: 700, receiveWindow: 1 << 20,
                                                 maximumControlMessageLength: 300, reassemblyTimeout: 1)
        for trial in 0..<300 {
            let write = [20, 23, 185][random.below(3)]
            var receiver = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: write, creditMode: .plaintext)
            XCTAssertNotNil(receiver.nextFragment(), "the initial grant")
            // The endpoint's reassembly bound: max(700, 300 + 1).
            var reference = BRPReference(maximum: 701, maximumAge: 1)
            var queues: [[[UInt8]]] = [[], []]
            for index in 0..<(1 + random.below(4)) {
                let controlSize = random.below(301), dataSize = 1 + random.below(700)
                let body = random.bytes(controlSize)
                queues[0] += brpFragments([BLEControlKind.application] + body, channel: 0, id: UInt8(index), write: write)
                queues[1] += brpFragments(random.bytes(dataSize), channel: 1, id: UInt8(index), write: write)
            }
            var now: TimeInterval = 50
            var controlBytes: UInt64 = 0
            var dataBytes: UInt64 = 0
            var failure: BLEFlowError?
            var step = 0
            while failure == nil, !queues[0].isEmpty || !queues[1].isEmpty {
                let pick = queues[0].isEmpty ? 1 : queues[1].isEmpty ? 0 : random.below(2)
                var fragment = queues[pick].removeFirst()
                switch random.below(60) {
                case 0: fragment[1] &+= 1
                case 1: fragment[0] ^= 0x40
                case 2: fragment = Array(fragment.prefix(random.below(3)))
                case 3: fragment[0] = (fragment[0] & 0xC0) | 5
                default: break
                }
                switch random.below(10) {
                case 0: if let oldest = reference.partials.map(\.started).min() { now = oldest + 1 }
                case 1: if let oldest = reference.partials.map(\.started).min() { now = (oldest + 1).nextUp }
                default: now += 0.125
                }
                let expected: Result<BLEFlowInbound?, BLEFlowError>
                if reference.expire(now: now).contains(1) {
                    expected = .failure(.partialDataExpired)
                } else {
                    if fragment.first.map({ $0 & 0x3F }) == 0 { controlBytes += UInt64(fragment.count) }
                    switch reference.accept(fragment, now: now, expiring: false) {
                    case .pending: expected = .success(nil)
                    case .failed(let error): expected = .failure(.framing(error))
                    case .message(0, let message): expected = .success(.control(Data(message.dropFirst())))
                    case .message(_, let message):
                        dataBytes += UInt64(message.count)
                        expected = .success(.dataAvailable)
                    }
                }
                let input = random.below(2) == 0 ? Data(fragment) : brpSlice(fragment, offset: 1 + random.below(9))
                let actual: Result<BLEFlowInbound?, BLEFlowError>
                do { actual = .success(try receiver.receive(input, now: now)) } catch let error as BLEFlowError {
                    actual = .failure(error)
                }
                let label = "trial \(trial) step \(step) write \(write)"
                XCTAssertEqual(actual, expected, label)
                if case .failure(let error) = expected { failure = error }
                XCTAssertEqual(receiver.failure, failure, label)
                let metrics = receiver.metrics(now: now)
                XCTAssertEqual(metrics.controlBytesReceived, controlBytes, label)
                XCTAssertEqual(metrics.dataBytesReceived, dataBytes, label)
                step += 1
            }
            if let failure {
                XCTAssertThrowsError(try receiver.receive(Data(brpFragments([0], channel: 0, id: 0, write: write)[0]), now: now)) {
                    XCTAssertEqual($0 as? BLEFlowError, failure, "trial \(trial): failed stays failed")
                }
                XCTAssertEqual(receiver.metrics(now: now).controlBytesReceived, controlBytes, "trial \(trial)")
            }
        }
    }

    /// A data partial exactly `reassemblyTimeout` old completes; one ulp older fails the
    /// endpoint. A control partial one ulp too old is dropped silently, and only its orphaned
    /// continuation fails.
    func testFlowExpiryBoundary() throws {
        let configuration = BLEFlowConfiguration(receiveWindow: 64 * 1024, reassemblyTimeout: 2)
        let data = brpFragments([UInt8](repeating: 3, count: 60), channel: 1, id: 0, write: 20)
        let control = brpFragments([BLEControlKind.application] + [UInt8](repeating: 4, count: 59), channel: 0, id: 0, write: 20)

        var onTime = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertNotNil(onTime.nextFragment())
        XCTAssertNil(try onTime.receive(Data(data[0]), now: 4))
        for fragment in data.dropFirst().dropLast() { XCTAssertNil(try onTime.receive(brpSlice(fragment, offset: 2), now: 6)) }
        XCTAssertEqual(try onTime.receive(Data(data[data.count - 1]), now: 6), .dataAvailable)
        XCTAssertEqual(onTime.readData(), Data(repeating: 3, count: 60))

        var late = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertNotNil(late.nextFragment())
        XCTAssertNil(try late.receive(Data(data[0]), now: 4))
        XCTAssertThrowsError(try late.receive(Data(control[0]), now: (6.0).nextUp)) {
            XCTAssertEqual($0 as? BLEFlowError, .partialDataExpired)
        }
        XCTAssertEqual(late.metrics(now: 7).controlBytesReceived, 0, "expiry fails before the fragment is counted")

        var quiet = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertNil(try quiet.receive(Data(control[0]), now: 4))
        XCTAssertNil(try quiet.receive(Data(control[1]), now: 6))
        XCTAssertThrowsError(try quiet.receive(Data(control[2]), now: (6.0).nextUp)) {
            XCTAssertEqual($0 as? BLEFlowError, .framing(.continuationWithoutStart(.control)))
        }
        XCTAssertEqual(quiet.metrics(now: 7).controlBytesReceived, UInt64(control[0].count + control[1].count + control[2].count))
    }
}
