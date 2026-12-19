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

/// FIFO with a moving head: push and pop are O(1) amortised, where `Array.removeFirst()` is
/// O(n) and made draining a queue of n fragments O(n²). Taken slots are cleared so their
/// memory is released at once, and cut off when the queue empties or, on a push, once they are
/// at least 32 and half the array. Cutting on a push, not a pop (BLE send pass, #52): a queue
/// filled and then drained, as the outbox's data queue is (one message at a time), never moves
/// the elements still queued; a queue that keeps both pushing and popping stays as bounded.
struct BLEQueue<Element: Sendable>: Sendable {
    private var items: [Element?] = []
    private var head = 0

    var isEmpty: Bool { head == items.count }
    var first: Element? { isEmpty ? nil : items[head] }

    mutating func push(_ element: Element) {
        if head >= 32, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        items.append(element)
    }

    mutating func pop() -> Element? {
        guard head < items.count else { return nil }
        // Moved out, leaving nil: no reference count change for the element.
        var element: Element?
        swap(&element, &items[head])
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        }
        return element
    }

    /// `first == other`, with the head compared where it sits rather than returned as an
    /// `Optional` copy first (#49).
    func firstEquals(_ other: Element) -> Bool where Element: Equatable {
        guard head < items.count, let element = items[head] else { return false }
        return element == other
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

        /// Copies `payload` to the next free bytes of the buffer. The caller has checked that it
        /// fits, and that the buffer has one owner (a copy left in the slot during the write once
        /// duplicated the message per fragment), so it is written in place.
        mutating func copy(_ payload: UnsafeRawBufferPointer) {
            let at = received
            guard !payload.isEmpty else { return }
            buffer.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                UnsafeMutableRawBufferPointer(rebasing: target[at..<(at + payload.count)]).copyMemory(from: payload)
            }
            received = at + payload.count
        }
    }
    /// One slot per channel, stored inline rather than in an array (`BLEChannel` has two cases),
    /// so a partial is read and written in place: no array bounds or uniqueness check, and no
    /// copy out of a slot and back per fragment.
    private var controlPartial: Partial?
    private var dataPartial: Partial?

    public init(maximumMessageLength: Int = 64 * 1024, maximumAge: TimeInterval = 10) {
        self.maximumMessageLength = min(maximumMessageLength, BLEFragmenter.maximumMessageLength)
        self.maximumAge = maximumAge
    }

    /// Bytes currently held for incomplete messages.
    public var bufferedBytes: Int { (controlPartial?.received ?? 0) + (dataPartial?.received ?? 0) }

    /// Returns a complete message, or nil while more fragments are needed. The fragment is
    /// read in place (it may be a slice); only its payload is copied, once, into the message.
    public mutating func accept(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        _ = dropExpired(now: now)
        return try acceptExpired(fragment, now: now)
    }

    /// `accept` for a caller that has just run `expire(now:)` or `dropExpired(now:)` with the
    /// same `now`, which makes a second expiry pass a no-op.
    mutating func acceptExpired(_ fragment: Data, now: TimeInterval) throws -> (BLEChannel, Data)? {
        try fragment.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in try accept(bytes: bytes, now: now) }
    }

    /// `acceptExpired` on the fragment's bytes (`BLEFlowEndpoint.receive` reads them once for
    /// routing and reassembly). Header, checks and payload come from one buffer pointer: no
    /// `Data` subscript or second `withUnsafeBytes` per fragment.
    mutating func accept(bytes: UnsafeRawBufferPointer, now: TimeInterval) throws -> (BLEChannel, Data)? {
        guard bytes.count >= BLEFragmenter.continuationHeaderLength else { throw BLEFramingError.emptyFragment }
        let flags = bytes[0]
        guard let channel = BLEChannel(rawValue: flags & 0x3F) else { throw BLEFramingError.unknownChannel(flags & 0x3F) }
        let limit = maximumMessageLength
        let message: Data?
        switch channel {
        case .control: message = try Self.fill(bytes, channel: channel, slot: &controlPartial, limit: limit, now: now)
        case .data: message = try Self.fill(bytes, channel: channel, slot: &dataPartial, limit: limit, now: now)
        }
        guard let message else { return nil }
        return (channel, message)
    }

    /// One fragment of `channel` against its slot. Checks run in the documented order with the
    /// documented errors; every error after the slot was found drops it.
    private static func fill(_ bytes: UnsafeRawBufferPointer, channel: BLEChannel, slot: inout Partial?,
                             limit: Int, now: TimeInterval) throws -> Data? {
        let flags = bytes[0]
        let isLast = flags & 0x40 != 0
        let messageID = bytes[1]

        if flags & 0x80 != 0 {
            guard bytes.count >= BLEFragmenter.firstHeaderLength else { slot = nil; throw BLEFramingError.emptyFragment }
            if slot != nil { slot = nil; throw BLEFramingError.interleavedMessage(channel) }
            let expected = Int(bytes[2]) << 8 | Int(bytes[3])
            guard expected <= limit else { throw BLEFramingError.messageTooLarge(expected) }
            let payload = UnsafeRawBufferPointer(rebasing: bytes[BLEFragmenter.firstHeaderLength...])
            guard payload.count <= expected else { throw BLEFramingError.lengthMismatch(channel) }
            if isLast {
                guard payload.count == expected else { throw BLEFramingError.lengthMismatch(channel) }
                return payload.isEmpty ? Data() : Data(bytes: payload.baseAddress!, count: payload.count)
            }
            // The declared length (bounded above) allocated once, exactly; continuations are
            // copied into place, with no reallocation and no `Data` call per fragment but one.
            var partial = Partial(messageID: messageID, expected: expected, received: 0,
                                  buffer: BLEFragmenter.exactBuffer(expected), startedAt: now)
            partial.copy(payload)
            slot = partial
            return nil
        }

        guard let partialID = slot?.messageID else { throw BLEFramingError.continuationWithoutStart(channel) }
        guard partialID == messageID else { slot = nil; throw BLEFramingError.interleavedMessage(channel) }
        let payload = UnsafeRawBufferPointer(rebasing: bytes[BLEFragmenter.continuationHeaderLength...])
        let filled = slot!.received + payload.count
        // Past the declared length, or a last fragment short of it: the same error either way,
        // and the partial is dropped, so the copy the checks once followed is skipped.
        guard filled <= slot!.expected, !isLast || filled == slot!.expected else {
            slot = nil
            throw BLEFramingError.lengthMismatch(channel)
        }
        guard isLast else {
            slot!.copy(payload)  // in place
            return nil
        }
        // Taken out of the slot before the last write, so the message's buffer has one owner.
        var partial = slot!
        slot = nil
        partial.copy(payload)
        return partial.buffer
    }

    /// Drops `slot`'s partial if older than `maximumAge`; whether it did.
    private static func dropIfOld(_ slot: inout Partial?, now: TimeInterval, maximumAge: TimeInterval) -> Bool {
        guard let startedAt = slot?.startedAt, now - startedAt > maximumAge else { return false }
        slot = nil
        return true
    }

    /// `expire(now:)` without building its array: drops the same partials and returns whether
    /// the data channel's was one (`expire(now:).contains(.data)`).
    @discardableResult
    mutating func dropExpired(now: TimeInterval) -> Bool {
        let age = maximumAge
        _ = Self.dropIfOld(&controlPartial, now: now, maximumAge: age)
        return Self.dropIfOld(&dataPartial, now: now, maximumAge: age)
    }

    /// Drops partial messages older than `maximumAge`. Returns the channels dropped, in raw
    /// value order.
    @discardableResult
    public mutating func expire(now: TimeInterval) -> [BLEChannel] {
        let age = maximumAge
        var dropped: [BLEChannel] = []
        if Self.dropIfOld(&controlPartial, now: now, maximumAge: age) { dropped.append(.control) }
        if Self.dropIfOld(&dataPartial, now: now, maximumAge: age) { dropped.append(.data) }
        return dropped
    }

    public mutating func reset() {
        controlPartial = nil
        dataPartial = nil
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
    /// Next message ID per channel: two stored bytes, not a heap array read and written (bounds
    /// and uniqueness checks) once per message (#53).
    private var nextControlID: UInt8 = 0
    private var nextDataID: UInt8 = 0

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
        switch channel {
        case .control:
            guard controlBytes + size <= controlByteLimit else { return false }
            BLEFragmenter.forEachFragment(of: message, channel: channel, messageID: nextControlID,
                                          maximumWriteLength: write, wireLength: size) { control.push($0) }
            controlBytes += size
            nextControlID &+= 1
        case .data:
            guard dataBytes + size <= dataByteLimit else { return false }
            BLEFragmenter.forEachFragment(of: message, channel: channel, messageID: nextDataID,
                                          maximumWriteLength: write, wireLength: size) { data.push($0) }
            dataBytes += size
            nextDataID &+= 1
        }
        return true
    }

    /// The fragment `next()` would return, without removing it. Lets a writer retry a
    /// fragment the radio refused because its transmit queue was full.
    public func peek() -> Data? { control.first ?? data.first }

    /// `peek() == fragment` without copying the head out of its queue (#49). `Data ==` compares
    /// counts, then returns at once when both point at the same bytes, so the fragment `peek()`
    /// handed out matches without its bytes being read; other storage is compared byte for byte.
    func headEquals(_ fragment: Data) -> Bool {
        control.isEmpty ? data.firstEquals(fragment) : control.firstEquals(fragment)
    }

    /// The next fragment to write when the link reports it can accept one. O(1) amortised.
    public mutating func next() -> Data? { take()?.0 }

    /// `next()` and whether the fragment is a control one, which the queue it came from gives
    /// (each queue holds only its channel's fragments), so `BLEFlowEndpoint` need not read the
    /// flags byte (#50).
    mutating func take() -> (Data, Bool)? {
        if let fragment = control.pop() {
            controlBytes -= fragment.count
            return (fragment, true)
        }
        guard let fragment = data.pop() else { return nil }
        dataBytes -= fragment.count
        return (fragment, false)
    }

    /// Drops queued data, for example on cancellation or migration away from BLE.
    public mutating func discardData() {
        data.removeAll()
        dataBytes = 0
    }
}
