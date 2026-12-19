import Foundation

/// Logical channels multiplexed over one BLE connection. Control always has priority.
public enum BLEChannel: UInt8, CaseIterable, Sendable {
    case control = 0, data = 1
}

public enum BLEFramingError: Error, Equatable, Sendable {
    case writeLengthTooSmall(Int), messageTooLarge(Int), emptyFragment, unknownChannel(UInt8)
    case continuationWithoutStart(BLEChannel), interleavedMessage(BLEChannel), lengthMismatch(BLEChannel)
}

/// Splits messages into BLE-sized fragments.
///
/// Fragment layout, big-endian:
/// `[flags:1][message:1]` then, on the first fragment only, `[total:2]`, then payload.
/// `flags` = 0x80 first, 0x40 last, low 6 bits the channel. A one-fragment message has both bits.
/// Integrity and confidentiality come from the authenticated encryption layer above
/// (S1.1), not from this framing, which authenticates nothing per fragment
/// (docs/SECURITY.md gap 2). A forged, replayed or corrupted fragment can therefore only
/// fail reassembly (`BLEFramingError`, and the flow endpoint above fails the link), or
/// complete a message of at most its declared length that the Noise control session or the
/// BLE data session then refuses to open, which also ends the link. Every partial message is
/// bounded by its declared length, `maximumMessageLength` and `maximumAge`. Credit grants no
/// longer rely on this layer once sealed credit is negotiated (`BLECreditMode`).
public enum BLEFragmenter {
    public static let firstHeaderLength = 4
    public static let continuationHeaderLength = 2
    /// Smallest usable write: ATT's default 23-byte MTU leaves 20 bytes.
    public static let minimumWriteLength = 20
    public static let maximumMessageLength = Int(UInt16.max)

    /// One allocation per fragment, sized exactly, and the result array sized once up front.
    public static func fragments(of message: Data, channel: BLEChannel, messageID: UInt8,
                                 maximumWriteLength: Int) throws -> [Data] {
        guard maximumWriteLength >= minimumWriteLength else { throw BLEFramingError.writeLengthTooSmall(maximumWriteLength) }
        guard message.count <= maximumMessageLength else { throw BLEFramingError.messageTooLarge(message.count) }
        let laterRoom = maximumWriteLength - continuationHeaderLength
        let rest = max(0, message.count - (maximumWriteLength - firstHeaderLength))
        var result: [Data] = []
        result.reserveCapacity(1 + (rest + laterRoom - 1) / laterRoom)
        var offset = message.startIndex
        var first = true
        repeat {
            let header = first ? firstHeaderLength : continuationHeaderLength
            let room = maximumWriteLength - header
            let end = message.index(offset, offsetBy: min(room, message.endIndex - offset))
            let isLast = end == message.endIndex
            let flags = channel.rawValue | (first ? 0x80 : 0) | (isLast ? 0x40 : 0)
            var fragment = Data(capacity: header + (end - offset))
            // flags, message ID, then (first fragment only) the length big-endian: the first
            // `header` bytes of this tuple, in one pointer append. Two to four `append(_: UInt8)`
            // each went `insert` → `replaceSubrange` with a `CollectionOfOne` (EFFICIENCY.md,
            // Data copy forms, #31).
            let headerBytes = (flags, messageID,
                               UInt8(truncatingIfNeeded: message.count >> 8), UInt8(truncatingIfNeeded: message.count))
            withUnsafeBytes(of: headerBytes) { fragment.append($0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: header) }
            fragment.append(message[offset..<end])
            result.append(fragment)
            offset = end
            first = false
        } while offset < message.endIndex
        return result
    }
}

extension BLEChannel {
    /// Slots for per-channel state indexed by raw value (0 control, 1 data).
    static let slotCount = Int(allCases.map(\.rawValue).max() ?? 0) + 1
}

/// FIFO with a moving head: push and pop are O(1) amortised, where `Array.removeFirst()` is
/// O(n) and made draining a queue of n fragments O(n²). Taken slots are cleared so their
/// memory is released at once.
struct BLEQueue<Element: Sendable>: Sendable {
    private var items: [Element?] = []
    private var head = 0

    var isEmpty: Bool { head == items.count }
    var first: Element? { isEmpty ? nil : items[head] }

    mutating func push(_ element: Element) { items.append(element) }

    mutating func push(contentsOf elements: [Element]) {
        items.reserveCapacity(items.count + elements.count)
        for element in elements { items.append(element) }
    }

    mutating func pop() -> Element? {
        guard head < items.count else { return nil }
        let element = items[head]
        items[head] = nil
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 32, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return element
    }

    mutating func removeAll() {
        items.removeAll()
        head = 0
    }
}

/// Reassembles fragments per channel with hard bounds on size and age. Any protocol
/// violation drops that channel's partial message and reports an error; the caller
/// decides whether to tear the link down.
public struct BLEReassembler: Sendable {
    public let maximumMessageLength: Int
    public let maximumAge: TimeInterval

    private struct Partial: Sendable {
        var messageID: UInt8
        var expected: Int
        var buffer: Data
        var startedAt: TimeInterval
    }
    /// One slot per channel, indexed by raw value.
    private var partials = [Partial?](repeating: nil, count: BLEChannel.slotCount)

    public init(maximumMessageLength: Int = 64 * 1024, maximumAge: TimeInterval = 10) {
        self.maximumMessageLength = min(maximumMessageLength, BLEFragmenter.maximumMessageLength)
        self.maximumAge = maximumAge
    }

    /// Bytes currently held for incomplete messages.
    public var bufferedBytes: Int { partials.reduce(0) { $0 + ($1?.buffer.count ?? 0) } }

    /// Returns a complete message, or nil while more fragments are needed. The fragment is
    /// read in place (it may be a slice); only its payload is copied, once, into the message.
    public mutating func accept(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        expire(now: now)
        guard fragment.count >= BLEFragmenter.continuationHeaderLength else { throw BLEFramingError.emptyFragment }
        let start = fragment.startIndex
        let flags = fragment[start]
        guard let channel = BLEChannel(rawValue: flags & 0x3F) else { throw BLEFramingError.unknownChannel(flags & 0x3F) }
        let slot = Int(channel.rawValue)
        let isFirst = flags & 0x80 != 0
        let isLast = flags & 0x40 != 0
        let messageID = fragment[start + 1]

        if isFirst {
            guard fragment.count >= BLEFragmenter.firstHeaderLength else { partials[slot] = nil; throw BLEFramingError.emptyFragment }
            if partials[slot] != nil { partials[slot] = nil; throw BLEFramingError.interleavedMessage(channel) }
            let expected = Int(fragment[start + 2]) << 8 | Int(fragment[start + 3])
            guard expected <= maximumMessageLength else { throw BLEFramingError.messageTooLarge(expected) }
            let payload = fragment[(start + BLEFragmenter.firstHeaderLength)...]
            guard payload.count <= expected else { throw BLEFramingError.lengthMismatch(channel) }
            if isLast {
                guard payload.count == expected else { throw BLEFramingError.lengthMismatch(channel) }
                return (channel, Data(payload))
            }
            // Sized for the declared length (already bounded above), so continuations append
            // without reallocating.
            var buffer = Data(capacity: expected)
            buffer.append(payload)
            partials[slot] = Partial(messageID: messageID, expected: expected, buffer: buffer, startedAt: now)
            return nil
        }

        guard var partial = partials[slot] else { throw BLEFramingError.continuationWithoutStart(channel) }
        // Taken out of its slot before the append, so the buffer has one owner and grows in
        // place. Appending while the slot still held a copy duplicated the whole partial
        // message on every fragment: O(n²) per message. Every path below either puts it back
        // or drops it, as before.
        partials[slot] = nil
        guard partial.messageID == messageID else { throw BLEFramingError.interleavedMessage(channel) }
        let payload = fragment[(start + BLEFragmenter.continuationHeaderLength)...]
        guard partial.buffer.count + payload.count <= partial.expected else { throw BLEFramingError.lengthMismatch(channel) }
        partial.buffer.append(payload)
        if isLast {
            guard partial.buffer.count == partial.expected else { throw BLEFramingError.lengthMismatch(channel) }
            return (channel, partial.buffer)
        }
        partials[slot] = partial
        return nil
    }

    /// Drops partial messages older than `maximumAge`. Returns the channels dropped, in raw
    /// value order.
    @discardableResult
    public mutating func expire(now: TimeInterval) -> [BLEChannel] {
        var dropped: [BLEChannel] = []
        for slot in partials.indices {
            guard let startedAt = partials[slot]?.startedAt, now - startedAt > maximumAge else { continue }
            partials[slot] = nil
            if let channel = BLEChannel(rawValue: UInt8(slot)) { dropped.append(channel) }
        }
        return dropped
    }

    public mutating func reset() {
        for slot in partials.indices { partials[slot] = nil }
    }
}

/// Outbound fragments for one BLE connection. Control fragments always go first, so
/// a mode change or goodbye is never stuck behind bulk data. Data is bounded so the
/// caller sees backpressure instead of unbounded memory growth.
public struct BLEOutbox: Sendable {
    public let dataByteLimit: Int
    public let controlByteLimit: Int
    public private(set) var maximumWriteLength: Int
    private var control = BLEQueue<Data>()
    private var data = BLEQueue<Data>()
    private var controlBytes = 0
    private var dataBytes = 0
    /// Next message ID per channel, indexed by raw value.
    private var nextID = [UInt8](repeating: 0, count: BLEChannel.slotCount)

    public init(maximumWriteLength: Int, dataByteLimit: Int = 64 * 1024, controlByteLimit: Int = 16 * 1024) {
        self.maximumWriteLength = maximumWriteLength
        self.dataByteLimit = dataByteLimit
        self.controlByteLimit = controlByteLimit
    }

    public var isEmpty: Bool { control.isEmpty && data.isEmpty }
    public var queuedDataBytes: Int { dataBytes }
    public var queuedControlBytes: Int { controlBytes }

    /// Applies a renegotiated write length to messages enqueued from now on.
    public mutating func updateMaximumWriteLength(_ length: Int) { maximumWriteLength = length }

    /// Queues one message. Returns false, queuing nothing, when it would exceed the bound.
    @discardableResult
    public mutating func enqueue(_ message: Data, on channel: BLEChannel) throws -> Bool {
        let id = nextID[Int(channel.rawValue)]
        let fragments = try BLEFragmenter.fragments(of: message, channel: channel, messageID: id,
                                                    maximumWriteLength: maximumWriteLength)
        let size = fragments.reduce(0) { $0 + $1.count }
        switch channel {
        case .control:
            guard controlBytes + size <= controlByteLimit else { return false }
            control.push(contentsOf: fragments)
            controlBytes += size
        case .data:
            guard dataBytes + size <= dataByteLimit else { return false }
            data.push(contentsOf: fragments)
            dataBytes += size
        }
        nextID[Int(channel.rawValue)] = id &+ 1
        return true
    }

    /// The fragment `next()` would return, without removing it. Lets a writer retry a
    /// fragment the radio refused because its transmit queue was full.
    public func peek() -> Data? { control.first ?? data.first }

    /// The next fragment to write when the link reports it can accept one. O(1) amortised.
    public mutating func next() -> Data? {
        if let fragment = control.pop() { controlBytes -= fragment.count; return fragment }
        guard let fragment = data.pop() else { return nil }
        dataBytes -= fragment.count
        return fragment
    }

    /// Drops queued data, for example on cancellation or migration away from BLE.
    public mutating func discardData() {
        data.removeAll()
        dataBytes = 0
    }
}
