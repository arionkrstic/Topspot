import Foundation
import XCTest
import TopspotCore

// One independent reference for the BLE fragment layout and reassembly rules, written from the
// documented rules without any of the fast path's structure (BLEFastPathTests, BLEReceivePathTests).
// Names are prefixed `bleRef`/`BLERef` so no other test file's helper is shadowed.

/// The documented layout: `[flags][id]`, `[length:2]` big-endian on the first fragment, then
/// payload up to the write length; flags 0x80 first, 0x40 last, low six bits the channel.
func bleRefFragments(_ message: [UInt8], channel: UInt8, id: UInt8, write: Int) -> [[UInt8]] {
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

/// `bytes` at index `offset` of a larger buffer (`fill` before it, `tail` after it), as a slice
/// whose `startIndex` is `offset`, as a link may deliver part of a larger read.
func bleRefSlice(_ bytes: [UInt8], offset: Int, fill: UInt8 = 0xEE, tail: [UInt8] = [0xEE, 0xEE, 0xEE]) -> Data {
    let backing = Data(repeating: fill, count: offset) + Data(bytes) + Data(tail)
    return backing[offset..<(offset + bytes.count)]
}

/// One reassembly step: nothing yet, a message on a channel key, or an error.
enum BLERefOutcome: Equatable {
    case pending
    case message(UInt8, [UInt8])
    case failed(BLEFramingError)
}

/// `BLEReassembler.accept` (or anything returning its result) as an outcome; a returned message
/// must have its own storage from index 0.
func bleRefOutcome(_ body: () throws -> (BLEChannel, Data)?) -> BLERefOutcome {
    do {
        guard case let (channel, data)? = try body() else { return .pending }
        XCTAssertEqual(data.startIndex, 0, "a returned message has its own storage from index 0")
        return .message(channel.rawValue, [UInt8](data))
    } catch let error as BLEFramingError {
        return .failed(error)
    } catch {
        XCTFail("unexpected error \(error)")
        return .pending
    }
}

/// Reassembly as specified, one channel key at a time: a list of partials searched by key, each
/// payload kept as an array; per channel at most one partial, dropped on any error, bounded by its
/// declared length and by age (`now - started > maximumAge`: equal is kept).
struct BLERefReassembler {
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

    mutating func accept(_ fragment: [UInt8], now: TimeInterval, expiring: Bool = true) -> BLERefOutcome {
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
