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

    /// The fragments of `message`, in order. They share one exactly sized buffer written in one
    /// pass: one allocation per message, not one per fragment. Each is a slice of that buffer
    /// (only the first starts at index 0, so read a fragment from its `startIndex`), and a
    /// fragment kept keeps the whole buffer, at most one message's wire bytes, alive.
    public static func fragments(of message: Data, channel: BLEChannel, messageID: UInt8,
                                 maximumWriteLength: Int) throws -> [Data] {
        try check(message.count, maximumWriteLength: maximumWriteLength)
        let wire = wireLength(message.count, maximumWriteLength: maximumWriteLength)
        var result: [Data] = []
        result.reserveCapacity((wire + maximumWriteLength - 1) / maximumWriteLength)
        forEachFragment(of: message, channel: channel, messageID: messageID, maximumWriteLength: maximumWriteLength,
                        wireLength: wire) { result.append($0) }
        return result
    }

    /// The errors `fragments(of:...)` throws, in its order: write length, then message size.
    static func check(_ count: Int, maximumWriteLength: Int) throws {
        guard maximumWriteLength >= minimumWriteLength else { throw BLEFramingError.writeLengthTooSmall(maximumWriteLength) }
        guard count <= maximumMessageLength else { throw BLEFramingError.messageTooLarge(count) }
    }

    /// Bytes of all fragments of a `length`-byte message at a usable `maximumWriteLength`: the
    /// message, a 4-byte header on the first fragment and a 2-byte header on each continuation.
    static func wireLength(_ length: Int, maximumWriteLength: Int) -> Int {
        let laterRoom = maximumWriteLength - continuationHeaderLength
        let continuations = (max(0, length - (maximumWriteLength - firstHeaderLength)) + laterRoom - 1) / laterRoom
        return length + firstHeaderLength + continuations * continuationHeaderLength
    }

    /// `count` bytes in storage of exactly that capacity: `Data(capacity:)` is exact, where
    /// `Data(count:)` reserves headroom. Zeroed once; every caller overwrites all of it.
    static func exactBuffer(_ count: Int) -> Data {
        var data = Data(capacity: count)
        data.count = count
        return data
    }

    /// Writes every fragment of a checked message into one buffer of `wireLength` bytes (one
    /// allocation per message, not per fragment), then passes the fragments to `body` in order.
    /// Every fragment but the last fills the write exactly (4 + (w − 4), then 2 + (w − 2)), so
    /// fragment k is bytes k·w ..< min((k + 1)·w, wire) of the buffer: a slice sharing its storage.
    /// Layout per fragment, big-endian: flags (0x80 first, 0x40 last, low 6 bits the channel), the
    /// message ID, on the first fragment the message length, then the next payload bytes.
    static func forEachFragment(of message: Data, channel: BLEChannel, messageID: UInt8, maximumWriteLength: Int,
                                wireLength wire: Int, _ body: (Data) -> Void) {
        let count = message.count
        var buffer = exactBuffer(wire)
        buffer.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            message.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                var read = 0, write = 0
                repeat {
                    let first = write == 0
                    let header = first ? firstHeaderLength : continuationHeaderLength
                    let take = min(maximumWriteLength - header, count - read)
                    target[write] = channel.rawValue | (first ? 0x80 : 0) | (read + take == count ? 0x40 : 0)
                    target[write + 1] = messageID
                    if first {
                        target[2] = UInt8(truncatingIfNeeded: count >> 8)
                        target[3] = UInt8(truncatingIfNeeded: count)
                    }
                    if take > 0 {
                        UnsafeMutableRawBufferPointer(rebasing: target[(write + header)..<(write + header + take)])
                            .copyMemory(from: UnsafeRawBufferPointer(rebasing: source[read..<(read + take)]))
                    }
                    read += take
                    write += header + take
                } while read < count
            }
        }
        guard wire > maximumWriteLength else { return body(buffer) }
        var start = 0
        while start < wire {
            let end = min(start + maximumWriteLength, wire)
            body(buffer[start..<end])
            start = end
        }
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

    mutating func pop() -> Element? {
        guard head < items.count else { return nil }
        // Moved out, leaving nil: no reference count change for the element.
        var element: Element?
        swap(&element, &items[head])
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
        /// The declared length; `buffer` holds that many bytes, of which `received` are filled.
        var expected: Int
        var received: Int
        var buffer: Data
        var startedAt: TimeInterval

        /// Copies the fragment's payload (its bytes after `header`) to the next free bytes of the
        /// buffer. The caller has checked that it fits.
        mutating func copyPayload(of fragment: Data, after header: Int) {
            let count = fragment.count - header
            guard count > 0 else { return }
            let at = received
            fragment.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                buffer.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                    UnsafeMutableRawBufferPointer(rebasing: target[at..<(at + count)])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: source[header...]))
                }
            }
            received = at + count
        }
    }
    /// One slot per channel, indexed by raw value.
    private var partials = [Partial?](repeating: nil, count: BLEChannel.slotCount)

    public init(maximumMessageLength: Int = 64 * 1024, maximumAge: TimeInterval = 10) {
        self.maximumMessageLength = min(maximumMessageLength, BLEFragmenter.maximumMessageLength)
        self.maximumAge = maximumAge
    }

    /// Bytes currently held for incomplete messages.
    public var bufferedBytes: Int { partials.reduce(0) { $0 + ($1?.received ?? 0) } }

    /// Returns a complete message, or nil while more fragments are needed. The fragment is
    /// read in place (it may be a slice); only its payload is copied, once, into the message.
    public mutating func accept(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        expire(now: now)
        return try acceptExpired(fragment, now: now)
    }

    /// `accept` for a caller that has just run `expire(now:)` with the same `now`, which makes a
    /// second expiry pass a no-op (`BLEFlowEndpoint.receive`).
    mutating func acceptExpired(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        guard fragment.count >= BLEFragmenter.continuationHeaderLength else { throw BLEFramingError.emptyFragment }
        let start = fragment.startIndex
        let flags = fragment[start]
        guard let channel = BLEChannel(rawValue: flags & 0x3F) else { throw BLEFramingError.unknownChannel(flags & 0x3F) }
        let slot = Int(channel.rawValue)
        let isLast = flags & 0x40 != 0
        let messageID = fragment[start + 1]

        if flags & 0x80 != 0 {
            guard fragment.count >= BLEFragmenter.firstHeaderLength else { partials[slot] = nil; throw BLEFramingError.emptyFragment }
            if partials[slot] != nil { partials[slot] = nil; throw BLEFramingError.interleavedMessage(channel) }
            let expected = Int(fragment[start + 2]) << 8 | Int(fragment[start + 3])
            guard expected <= maximumMessageLength else { throw BLEFramingError.messageTooLarge(expected) }
            let count = fragment.count - BLEFragmenter.firstHeaderLength
            guard count <= expected else { throw BLEFramingError.lengthMismatch(channel) }
            if isLast {
                guard count == expected else { throw BLEFramingError.lengthMismatch(channel) }
                return (channel, count == 0 ? Data() : fragment.withUnsafeBytes {
                    Data(bytes: $0.baseAddress! + BLEFragmenter.firstHeaderLength, count: count)
                })
            }
            // The declared length (bounded above) allocated once, exactly; continuations are
            // copied into place, with no reallocation and no `Data` call per fragment but one.
            var partial = Partial(messageID: messageID, expected: expected, received: 0,
                                  buffer: BLEFragmenter.exactBuffer(expected), startedAt: now)
            partial.copyPayload(of: fragment, after: BLEFragmenter.firstHeaderLength)
            partials[slot] = partial
            return nil
        }

        guard var partial = partials[slot] else { throw BLEFramingError.continuationWithoutStart(channel) }
        // Taken out of its slot before the write, so the buffer has one owner and is written in
        // place. Writing while the slot still held a copy duplicated the whole partial message
        // on every fragment: O(n²) per message. Every path below either puts it back or drops it.
        partials[slot] = nil
        guard partial.messageID == messageID else { throw BLEFramingError.interleavedMessage(channel) }
        let count = fragment.count - BLEFragmenter.continuationHeaderLength
        guard partial.received + count <= partial.expected else { throw BLEFramingError.lengthMismatch(channel) }
        partial.copyPayload(of: fragment, after: BLEFragmenter.continuationHeaderLength)
        if isLast {
            guard partial.received == partial.expected else { throw BLEFramingError.lengthMismatch(channel) }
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
    /// The size is computed before fragmenting, so a message that does not fit is never framed,
    /// and fragments go straight into the queue with no intermediate array; the errors and their
    /// order are `BLEFragmenter.fragments(of:...)`'s.
    @discardableResult
    public mutating func enqueue(_ message: Data, on channel: BLEChannel) throws -> Bool {
        let write = maximumWriteLength
        try BLEFragmenter.check(message.count, maximumWriteLength: write)
        let size = BLEFragmenter.wireLength(message.count, maximumWriteLength: write)
        let id = nextID[Int(channel.rawValue)]
        switch channel {
        case .control:
            guard controlBytes + size <= controlByteLimit else { return false }
            BLEFragmenter.forEachFragment(of: message, channel: channel, messageID: id, maximumWriteLength: write,
                                          wireLength: size) { control.push($0) }
            controlBytes += size
        case .data:
            guard dataBytes + size <= dataByteLimit else { return false }
            BLEFragmenter.forEachFragment(of: message, channel: channel, messageID: id, maximumWriteLength: write,
                                          wireLength: size) { data.push($0) }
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
