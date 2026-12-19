import Foundation

/// Logical channels multiplexed over one BLE connection. Control always has priority.
public enum BLEChannel: UInt8, CaseIterable, Sendable {
    case control = 0
    case data = 1
}

public enum BLEFramingError: Error, Equatable, Sendable {
    case writeLengthTooSmall(Int)
    case messageTooLarge(Int)
    case emptyFragment
    case unknownChannel(UInt8)
    case continuationWithoutStart(BLEChannel)
    case interleavedMessage(BLEChannel)
    case lengthMismatch(BLEChannel)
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

    public static func fragments(of message: Data, channel: BLEChannel, messageID: UInt8,
                                 maximumWriteLength: Int) throws -> [Data] {
        guard maximumWriteLength >= minimumWriteLength else {
            throw BLEFramingError.writeLengthTooSmall(maximumWriteLength)
        }
        guard message.count <= maximumMessageLength else {
            throw BLEFramingError.messageTooLarge(message.count)
        }
        var result: [Data] = []
        var offset = message.startIndex
        var first = true
        repeat {
            let header = first ? firstHeaderLength : continuationHeaderLength
            let room = maximumWriteLength - header
            let end = message.index(offset, offsetBy: min(room, message.endIndex - offset))
            let isLast = end == message.endIndex
            var flags = channel.rawValue
            if first { flags |= 0x80 }
            if isLast { flags |= 0x40 }
            var fragment = Data([flags, messageID])
            if first {
                fragment.append(UInt8(truncatingIfNeeded: message.count >> 8))
                fragment.append(UInt8(truncatingIfNeeded: message.count))
            }
            fragment.append(message[offset..<end])
            result.append(fragment)
            offset = end
            first = false
        } while offset < message.endIndex
        return result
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
    private var partials: [UInt8: Partial] = [:]

    public init(maximumMessageLength: Int = 64 * 1024, maximumAge: TimeInterval = 10) {
        self.maximumMessageLength = min(maximumMessageLength, BLEFragmenter.maximumMessageLength)
        self.maximumAge = maximumAge
    }

    /// Bytes currently held for incomplete messages.
    public var bufferedBytes: Int { partials.values.reduce(0) { $0 + $1.buffer.count } }

    /// Returns a complete message, or nil while more fragments are needed.
    public mutating func accept(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        expire(now: now)
        guard fragment.count >= BLEFragmenter.continuationHeaderLength else { throw BLEFramingError.emptyFragment }
        let bytes = [UInt8](fragment)
        let flags = bytes[0]
        guard let channel = BLEChannel(rawValue: flags & 0x3F) else { throw BLEFramingError.unknownChannel(flags & 0x3F) }
        let isFirst = flags & 0x80 != 0
        let isLast = flags & 0x40 != 0
        let messageID = bytes[1]

        if isFirst {
            guard bytes.count >= BLEFragmenter.firstHeaderLength else {
                partials[channel.rawValue] = nil
                throw BLEFramingError.emptyFragment
            }
            if partials[channel.rawValue] != nil {
                partials[channel.rawValue] = nil
                throw BLEFramingError.interleavedMessage(channel)
            }
            let expected = Int(bytes[2]) << 8 | Int(bytes[3])
            guard expected <= maximumMessageLength else {
                throw BLEFramingError.messageTooLarge(expected)
            }
            let payload = Data(bytes[BLEFragmenter.firstHeaderLength...])
            guard payload.count <= expected else { throw BLEFramingError.lengthMismatch(channel) }
            if isLast {
                guard payload.count == expected else { throw BLEFramingError.lengthMismatch(channel) }
                return (channel, payload)
            }
            partials[channel.rawValue] = Partial(messageID: messageID, expected: expected, buffer: payload, startedAt: now)
            return nil
        }

        guard var partial = partials[channel.rawValue] else {
            throw BLEFramingError.continuationWithoutStart(channel)
        }
        guard partial.messageID == messageID else {
            partials[channel.rawValue] = nil
            throw BLEFramingError.interleavedMessage(channel)
        }
        partial.buffer.append(contentsOf: bytes[BLEFragmenter.continuationHeaderLength...])
        guard partial.buffer.count <= partial.expected else {
            partials[channel.rawValue] = nil
            throw BLEFramingError.lengthMismatch(channel)
        }
        if isLast {
            partials[channel.rawValue] = nil
            guard partial.buffer.count == partial.expected else { throw BLEFramingError.lengthMismatch(channel) }
            return (channel, partial.buffer)
        }
        partials[channel.rawValue] = partial
        return nil
    }

    /// Drops partial messages older than `maximumAge`. Returns the channels dropped.
    @discardableResult
    public mutating func expire(now: TimeInterval) -> [BLEChannel] {
        var dropped: [BLEChannel] = []
        for (key, partial) in partials where now - partial.startedAt > maximumAge {
            partials[key] = nil
            if let channel = BLEChannel(rawValue: key) { dropped.append(channel) }
        }
        return dropped.sorted { $0.rawValue < $1.rawValue }
    }

    public mutating func reset() { partials.removeAll() }
}

/// Outbound fragments for one BLE connection. Control fragments always go first, so
/// a mode change or goodbye is never stuck behind bulk data. Data is bounded so the
/// caller sees backpressure instead of unbounded memory growth.
public struct BLEOutbox: Sendable {
    public let dataByteLimit: Int
    public let controlByteLimit: Int
    public private(set) var maximumWriteLength: Int
    private var control: [Data] = []
    private var data: [Data] = []
    private var controlBytes = 0
    private var dataBytes = 0
    private var nextID: [UInt8: UInt8] = [:]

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
        let id = nextID[channel.rawValue, default: 0]
        let fragments = try BLEFragmenter.fragments(of: message, channel: channel, messageID: id,
                                                    maximumWriteLength: maximumWriteLength)
        let size = fragments.reduce(0) { $0 + $1.count }
        switch channel {
        case .control:
            guard controlBytes + size <= controlByteLimit else { return false }
            control.append(contentsOf: fragments)
            controlBytes += size
        case .data:
            guard dataBytes + size <= dataByteLimit else { return false }
            data.append(contentsOf: fragments)
            dataBytes += size
        }
        nextID[channel.rawValue] = id &+ 1
        return true
    }

    /// The fragment `next()` would return, without removing it. Lets a writer retry a
    /// fragment the radio refused because its transmit queue was full.
    public func peek() -> Data? { control.first ?? data.first }

    /// The next fragment to write when the link reports it can accept one.
    public mutating func next() -> Data? {
        if !control.isEmpty {
            let fragment = control.removeFirst()
            controlBytes -= fragment.count
            return fragment
        }
        if !data.isEmpty {
            let fragment = data.removeFirst()
            dataBytes -= fragment.count
            return fragment
        }
        return nil
    }

    /// Drops queued data, for example on cancellation or migration away from BLE.
    public mutating func discardData() {
        data.removeAll()
        dataBytes = 0
    }
}
