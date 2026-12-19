import Foundation

/// Errors from the BLE flow layer. Any error thrown by `BLEFlowEndpoint.receive` leaves the
/// endpoint failed: credit accounting can no longer be trusted, so the caller tears the
/// link down and both ends `reset()` before data moves again.
public enum BLEFlowError: Error, Equatable, Sendable {
    case emptyDataMessage
    case dataMessageTooLarge(Int)
    case controlMessageTooLarge(Int)
    case emptyControlEnvelope
    case unknownControlKind(UInt8)
    case creditMessageTooLarge(Int)
    case malformedCreditMessage
    case unsupportedCreditVersion(UInt8)
    /// The peer sent more data bytes than this end has granted.
    case creditExceeded(received: UInt64, limit: UInt64)
    /// A partly received data message aged out, so its bytes were never counted.
    case partialDataExpired
    case framing(BLEFramingError)
    /// A plaintext `BLECreditGrant` arrived after sealed credit was negotiated. An honest peer
    /// never sends one then, so it is forged or a downgrade attempt (docs/SECURITY.md gap 2).
    case plaintextCreditRefused
    /// A sealed grant arrived although this end negotiated plaintext credit with an older peer,
    /// or one was queued out of turn: not the grant `sealedGrantDue()` returned, or with no
    /// room left for it. Either way the control session can no longer be trusted to be in step.
    case sealedCreditRefused
    /// The caller's sealed grant is longer than `BLECreditGrant.maximumSealedLength`.
    case sealedCreditTooLarge(Int)
}

/// How credit grants travel on one BLE link (B2.3, docs/SECURITY.md gap 2).
///
/// The BLE adapters start every link in `awaitingAuthentication`: no grant is sent and none is
/// applied, so no data credit exists before the peer is authenticated and its capabilities are
/// known. The app then calls `negotiateCredit(sealed:)` once, from the peer's capability advert
/// opened under the Noise control session:
///
/// - `sealed`: both ends advertised `ControlFeatures.sealedCredit`. Grants travel only inside
///   the authenticated control session (the app seals `sealedGrantDue()` and hands it back to
///   `queueSealedGrant(_:sealed:)`; the peer's app opens it and calls `receiveSealedGrant(_:)`).
///   A plaintext grant on the radio then fails the endpoint, so it cannot raise credit or
///   downgrade the link.
/// - `plaintext`: the peer is an older build that knows only plaintext grants (D12). Grants
///   travel as before and gap 2 stays open for that peer. An endpoint created in this mode
///   grants from the start, as D12 did; a caller with no control session must ask for it
///   explicitly, because the initializer's default is `awaitingAuthentication` (D1.5).
///
/// The choice is sticky for the life of the endpoint: a later advert cannot change it.
public enum BLECreditMode: Equatable, Sendable {
    case awaitingAuthentication
    case sealed
    case plaintext
}

/// First byte of every message on the BLE control channel once the flow layer is in use.
/// Application control messages (pairing, Noise records, sealed grants) are carried opaquely
/// after `application`; plaintext credit grants (older peers only) are flow-layer messages of
/// their own kind.
public enum BLEControlKind {
    public static let application: UInt8 = 0x00
    public static let credit: UInt8 = 0xC7
}

/// A cumulative credit grant: the peer may send data messages until the total of their
/// payload bytes reaches `limit`. Cumulative limits make a lost or repeated grant harmless:
/// a later grant supersedes it, and a grant at or below the current limit is ignored.
///
/// Encoding, big-endian, exactly 10 bytes: `[kind:0xC7][version:1][limit:8]`. The same bytes
/// are the plaintext of a sealed grant inside the control session. Control-codec plaintext
/// starts with its version byte (1), so `isGrant(_:)` tells the two apart after opening.
public struct BLECreditGrant: Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let encodedLength = 10
    /// Upper bound for a grant as sealed by the control session. Topspot's Noise envelope is
    /// 27 bytes (1 kind + 10 + 16 tag); room for this much is reserved before sealing, so a
    /// sealed grant always fits and no Noise nonce is spent on a message that is then dropped.
    public static let maximumSealedLength = 64

    public let limit: UInt64

    public init(limit: UInt64) { self.limit = limit }

    public func encoded() -> Data {
        var data = Data([BLEControlKind.credit, BLECreditGrant.version])
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: limit >> UInt64(shift)))
        }
        return data
    }

    /// Size is checked before anything else is read.
    public static func decode(_ data: Data) throws -> BLECreditGrant {
        guard data.count <= encodedLength else { throw BLEFlowError.creditMessageTooLarge(data.count) }
        let bytes = [UInt8](data)
        guard bytes.count == encodedLength, bytes[0] == BLEControlKind.credit else {
            throw BLEFlowError.malformedCreditMessage
        }
        guard bytes[1] == version else { throw BLEFlowError.unsupportedCreditVersion(bytes[1]) }
        var limit: UInt64 = 0
        for byte in bytes[2...] { limit = limit << 8 | UInt64(byte) }
        return BLECreditGrant(limit: limit)
    }

    /// Whether opened control plaintext is a sealed grant rather than a control-codec message.
    public static func isGrant(_ plaintext: Data) -> Bool { plaintext.first == BLEControlKind.credit }
}

/// Bounds for one endpoint. Values are clamped so a data message always fits the window and
/// the send buffer (otherwise it could never be sent), and the control queue always has room
/// for one largest control message plus a credit grant, plaintext or sealed.
public struct BLEFlowConfiguration: Equatable, Sendable {
    /// Largest data message, in payload bytes. Larger streams are split by `enqueueDataStream`.
    public let maximumDataMessageLength: Int
    /// Data bytes this end lets the peer have outstanding: received but not yet read.
    public let receiveWindow: Int
    /// Data bytes accepted from the application and not yet released to the link. The
    /// default lets one 64 KiB stream write (a largest sealed record) into an empty buffer.
    public let sendBufferLimit: Int
    public let maximumControlMessageLength: Int
    /// Fragment bytes of queued control messages, grants included.
    public let controlQueueLimit: Int
    public let reassemblyTimeout: TimeInterval

    public init(maximumDataMessageLength: Int = 4096, receiveWindow: Int = 16 * 1024,
                sendBufferLimit: Int = 80 * 1024, maximumControlMessageLength: Int = 4096,
                controlQueueLimit: Int = 16 * 1024, reassemblyTimeout: TimeInterval = 10) {
        let data = min(max(1, maximumDataMessageLength), BLEFragmenter.maximumMessageLength)
        let control = min(max(1, maximumControlMessageLength), BLEFragmenter.maximumMessageLength - 1)
        self.maximumDataMessageLength = data
        self.receiveWindow = max(receiveWindow, data)
        self.sendBufferLimit = max(sendBufferLimit, data)
        self.maximumControlMessageLength = control
        self.controlQueueLimit = max(controlQueueLimit,
                                     BLEFlowConfiguration.worstCaseWireLength(control + 1)
                                         + BLEFlowConfiguration.worstCaseWireLength(BLEFlowConfiguration.largestGrantMessage))
        self.reassemblyTimeout = reassemblyTimeout
    }

    /// The longer of a plaintext grant and a sealed grant in its application envelope.
    static let largestGrantMessage = max(BLECreditGrant.encodedLength, 1 + BLECreditGrant.maximumSealedLength)

    /// Fragment bytes for an `length`-byte message at the smallest usable write length. No
    /// larger write length needs more, so this bounds a message at any usable write length.
    static func worstCaseWireLength(_ length: Int) -> Int {
        let firstRoom = BLEFragmenter.minimumWriteLength - BLEFragmenter.firstHeaderLength
        let laterRoom = BLEFragmenter.minimumWriteLength - BLEFragmenter.continuationHeaderLength
        let rest = max(0, length - firstRoom)
        let continuations = (rest + laterRoom - 1) / laterRoom
        return length + BLEFragmenter.firstHeaderLength + continuations * BLEFragmenter.continuationHeaderLength
    }
}

/// What a received fragment produced, if anything.
public enum BLEFlowInbound: Equatable, Sendable {
    /// An application control message, envelope removed.
    case control(Data)
    /// A data message was queued; take it with `readData()` to return its credit.
    case dataAvailable
    /// The peer raised this end's credit; the caller should offer the link more fragments.
    case creditGranted
}

/// Figures a demand policy can read (D03: bytes offered, oldest queue age, credits).
public struct BLEFlowMetrics: Equatable, Sendable {
    /// Data accepted from the application and not yet written: unreleased payload bytes plus
    /// fragment bytes (headers included) of the one message released to the link.
    public var queuedDataBytes: Int
    /// Age of the oldest data still queued, by the monotonic clock the caller passes; 0 if none.
    public var oldestQueuedAge: TimeInterval
    /// Data payload bytes written to the link.
    public var dataBytesSent: UInt64
    /// Data payload bytes of complete messages received.
    public var dataBytesReceived: UInt64
    /// Control fragment bytes, headers and grants included: the BLE control overhead.
    public var controlBytesSent: UInt64
    public var controlBytesReceived: UInt64
    /// Times data was ready to go but waited for credit, counted once per stall.
    public var creditStalls: Int
    public var isCreditStalled: Bool
    /// Bytes this end may still release before it needs another grant.
    public var availableCredit: UInt64
    /// Received data the application has not read yet. Never exceeds the receive window.
    public var unreadDataBytes: Int
    public var grantsSent: Int
    public var grantsReceived: Int
}

/// FIFO with a moving head; taken slots are cleared so their memory is released at once.
private struct BLEFlowFIFO<Element: Sendable>: Sendable {
    private var items: [Element?] = []
    private var head = 0

    var isEmpty: Bool { head == items.count }
    var first: Element? { isEmpty ? nil : items[head] }

    mutating func push(_ element: Element) { items.append(element) }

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

/// Flow control for one end of a BLE link, used identically by the Mac central and the
/// iPhone peripheral. It performs no I/O and reads no clock: the adapter offers fragments to
/// the radio when CoreBluetooth says the link can take one, feeds received fragments in, and
/// passes monotonic time.
///
/// - Pacing: `peekFragment()`/`commitFragment(_:)` (or `nextFragment()`) hand out one
///   fragment per "link can accept another" signal. Control fragments, grants included,
///   always go first (`BLEOutbox`).
/// - Credit: each end grants the other a cumulative byte limit with `BLECreditGrant`. A data
///   message is released to the link only when it fits the credit, so this end never has more
///   data outstanding than the peer granted. Grants follow application reads (`readData()`),
///   so a slow reader stops the sender instead of growing memory. A peer that sends past its
///   grant fails the endpoint. How grants travel is the `BLECreditMode`: nothing before
///   authentication, then sealed in the control session, or plaintext for an older peer.
/// - Framing below encryption: fragments carry no authentication of their own. A forged,
///   replayed or corrupted fragment can only (a) break framing or credit here, failing the
///   endpoint, or (b) complete a message that the authenticated layer above refuses: a sealed
///   control message or data record that does not open fails that session, and the apps then
///   reset the link. It can never raise credit in sealed mode, grow a buffer past its bound,
///   or deliver bytes the authenticated layer accepts. A plaintext grant in sealed mode fails
///   the endpoint.
/// - Bounds: unreleased data ≤ `sendBufferLimit`; released, unwritten data ≤ one message;
///   control fragments ≤ `controlQueueLimit`; partial reassembly ≤ one message per channel
///   and `reassemblyTimeout`; unread received data ≤ `receiveWindow`.
///
/// Only one data message is in the outbox at a time, so cancelling never cuts a message in
/// half on the wire and never loses credit.
public struct BLEFlowEndpoint: Sendable {
    public let configuration: BLEFlowConfiguration

    private struct Queued: Sendable {
        var message: Data
        var enqueuedAt: TimeInterval
    }

    private var outbox: BLEOutbox
    private var reassembler: BLEReassembler

    // Credit mode.
    private let initialCreditMode: BLECreditMode
    public private(set) var creditMode: BLECreditMode
    /// Highest grant received before negotiation, applied only if negotiation allows it.
    private var heldPlaintextLimit: UInt64?
    private var heldSealedLimit: UInt64?

    // Sending half.
    private var pending = BLEFlowFIFO<Queued>()
    private var pendingBytes = 0
    private var releasedEnqueuedAt: TimeInterval?
    private var sentTotal: UInt64 = 0
    private var creditLimit: UInt64 = 0
    private var stalled = false

    // Receiving half.
    private var inbox = BLEFlowFIFO<Data>()
    private var unreadBytes = 0
    private var receivedTotal: UInt64 = 0
    private var consumedTotal: UInt64 = 0
    private var advertisedLimit: UInt64 = 0
    private var grantOwed = true

    // Counters.
    private var dataBytesSent: UInt64 = 0
    private var dataBytesReceived: UInt64 = 0
    private var controlBytesSent: UInt64 = 0
    private var controlBytesReceived: UInt64 = 0
    private var creditStalls = 0
    private var grantsSent = 0
    private var grantsReceived = 0

    /// Set by the first receive error. Data stops; control may still be sent (for a goodbye).
    public private(set) var failure: BLEFlowError?

    /// A new endpoint owes the peer its initial grant. In `plaintext` mode that grant is the
    /// first fragment it offers; in `sealed` mode `sealedGrantDue()` returns it; while
    /// `awaitingAuthentication` it waits for negotiation. `reset()` returns to the mode given
    /// here. The default is `awaitingAuthentication` (D1.5), so an endpoint grants no credit
    /// until the peer's sealed capability advert has been read; `ControlCentral` and
    /// `ControlPeripheral` also pass it explicitly. `plaintext`, the D12 behaviour for a caller
    /// with no control session (tests, older peers), must be asked for by name.
    public init(configuration: BLEFlowConfiguration = BLEFlowConfiguration(), maximumWriteLength: Int,
                creditMode: BLECreditMode = .awaitingAuthentication) {
        self.configuration = configuration
        initialCreditMode = creditMode
        self.creditMode = creditMode
        outbox = BLEOutbox(maximumWriteLength: max(BLEFragmenter.minimumWriteLength, maximumWriteLength),
                           dataByteLimit: BLEFlowConfiguration.worstCaseWireLength(configuration.maximumDataMessageLength),
                           controlByteLimit: configuration.controlQueueLimit)
        reassembler = BLEReassembler(maximumMessageLength: max(configuration.maximumDataMessageLength,
                                                               configuration.maximumControlMessageLength + 1),
                                     maximumAge: configuration.reassemblyTimeout)
    }

    /// Applies a renegotiated write length to messages released from now on.
    public mutating func updateMaximumWriteLength(_ length: Int) {
        outbox.updateMaximumWriteLength(max(BLEFragmenter.minimumWriteLength, length))
    }

    /// Clears every queue, buffer, credit and counter. Both ends must reset together, which
    /// in practice means on link loss or reconnection.
    public mutating func reset() {
        self = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: outbox.maximumWriteLength,
                               creditMode: initialCreditMode)
    }

    // MARK: Credit negotiation

    /// Fixes how grants travel, once the peer's capability advert has opened under the
    /// authenticated control session: `sealed` when the peer advertised
    /// `ControlFeatures.sealedCredit`, otherwise plaintext for an older peer. Only the first
    /// call after `awaitingAuthentication` counts; later calls change nothing, so an advert
    /// cannot downgrade a sealed link. A grant held from before negotiation is applied if the
    /// chosen mode allows it, and a plaintext one is dropped under sealed credit. Returns
    /// `.creditGranted` when a held grant raised this end's credit. Throws, failing the
    /// endpoint, if the peer sealed a grant but did not advertise sealed credit.
    @discardableResult
    public mutating func negotiateCredit(sealed: Bool) throws -> BLEFlowInbound? {
        guard failure == nil, creditMode == .awaitingAuthentication else { return nil }
        let heldLimit = sealed ? heldSealedLimit : heldPlaintextLimit
        if !sealed, heldSealedLimit != nil {
            fail(.sealedCreditRefused)
            throw BLEFlowError.sealedCreditRefused
        }
        creditMode = sealed ? .sealed : .plaintext
        heldPlaintextLimit = nil
        heldSealedLimit = nil
        guard let limit = heldLimit, limit > creditLimit else { return nil }
        creditLimit = limit
        grantsReceived += 1
        return .creditGranted
    }

    /// In sealed mode, the grant this end owes the peer now, for the caller to seal in the
    /// control session and pass to `queueSealedGrant(_:sealed:)` straight away. nil when none
    /// is owed, in any other mode, after a failure, or while the control queue lacks room for
    /// a sealed grant (it stays owed; ask again on the next offer).
    public mutating func sealedGrantDue() -> BLECreditGrant? {
        guard creditMode == .sealed, grantOwed, failure == nil else { return nil }
        let limit = consumedTotal + UInt64(configuration.receiveWindow)
        guard limit > advertisedLimit else {
            grantOwed = false
            return nil
        }
        let room = BLEFlowConfiguration.worstCaseWireLength(1 + BLECreditGrant.maximumSealedLength)
        guard outbox.queuedControlBytes + room <= configuration.controlQueueLimit else { return nil }
        return BLECreditGrant(limit: limit)
    }

    /// Queues `sealed`, the control session's sealing of `grant.encoded()`, ahead of all data,
    /// and counts `grant` as advertised. `grant` must be the one `sealedGrantDue()` just
    /// returned. Sealing spent a control-session nonce, so anything that stops the sealed
    /// grant from going out fails the endpoint and throws: the link must be reset.
    public mutating func queueSealedGrant(_ grant: BLECreditGrant, sealed: Data) throws {
        if let failure { throw failure }
        let current = consumedTotal + UInt64(configuration.receiveWindow)
        guard creditMode == .sealed, grant.limit > advertisedLimit, grant.limit <= current else {
            fail(.sealedCreditRefused)
            throw BLEFlowError.sealedCreditRefused
        }
        guard sealed.count <= BLECreditGrant.maximumSealedLength else {
            fail(.sealedCreditTooLarge(sealed.count))
            throw BLEFlowError.sealedCreditTooLarge(sealed.count)
        }
        var envelope = Data([BLEControlKind.application])
        envelope.append(sealed)
        guard (try? outbox.enqueue(envelope, on: .control)) == true else {
            fail(.sealedCreditRefused)
            throw BLEFlowError.sealedCreditRefused
        }
        advertisedLimit = grant.limit
        if grant.limit == current { grantOwed = false }
        grantsSent += 1
    }

    /// A grant that arrived sealed: the plaintext the control session opened, for which
    /// `BLECreditGrant.isGrant` is true. Under sealed credit it raises this end's credit
    /// (`.creditGranted`); a repeated or lower grant changes nothing (cumulative limits). Before
    /// negotiation it is held. Under plaintext credit it fails the endpoint, as does a
    /// malformed grant.
    public mutating func receiveSealedGrant(_ plaintext: Data) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        do {
            let grant = try BLECreditGrant.decode(plaintext)
            switch creditMode {
            case .awaitingAuthentication:
                heldSealedLimit = max(heldSealedLimit ?? 0, grant.limit)
                return nil
            case .plaintext:
                throw BLEFlowError.sealedCreditRefused
            case .sealed:
                guard grant.limit > creditLimit else { return nil }
                creditLimit = grant.limit
                grantsReceived += 1
                return .creditGranted
            }
        } catch let error as BLEFlowError {
            fail(error)
            throw error
        }
    }

    // MARK: Sending

    /// Send-buffer room left for data, in payload bytes.
    public var freeSendBufferBytes: Int {
        failure == nil ? configuration.sendBufferLimit - pendingBytes : 0
    }

    /// Queues one data message. Returns false, queuing nothing, when the send buffer is full.
    @discardableResult
    public mutating func enqueueData(_ message: Data, now: TimeInterval) throws -> Bool {
        if let failure { throw failure }
        guard !message.isEmpty else { throw BLEFlowError.emptyDataMessage }
        guard message.count <= configuration.maximumDataMessageLength else {
            throw BLEFlowError.dataMessageTooLarge(message.count)
        }
        guard message.count <= freeSendBufferBytes else { return false }
        append(message, now: now)
        return true
    }

    /// Queues a byte stream as data messages of at most `maximumDataMessageLength`. All or
    /// nothing: returns false, queuing nothing, when the whole stream does not fit.
    @discardableResult
    public mutating func enqueueDataStream(_ bytes: Data, now: TimeInterval) throws -> Bool {
        if let failure { throw failure }
        guard bytes.count <= freeSendBufferBytes else { return false }
        let chunk = configuration.maximumDataMessageLength
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = bytes.index(offset, offsetBy: min(chunk, bytes.endIndex - offset))
            append(Data(bytes[offset..<end]), now: now)
            offset = end
        }
        return true
    }

    /// Queues an application control message ahead of all data. Returns false when the
    /// control queue is full.
    @discardableResult
    public mutating func sendControl(_ message: Data) throws -> Bool {
        guard message.count <= configuration.maximumControlMessageLength else {
            throw BLEFlowError.controlMessageTooLarge(message.count)
        }
        var envelope = Data([BLEControlKind.application])
        envelope.append(message)
        return try outbox.enqueue(envelope, on: .control)
    }

    /// Drops data not yet released to the link and returns its size. A message already being
    /// written finishes, so the peer's reassembly and both credit counts stay consistent.
    @discardableResult
    public mutating func cancelPendingData() -> Int {
        let dropped = pendingBytes
        pending.removeAll()
        pendingBytes = 0
        stalled = false
        return dropped
    }

    /// The fragment to write when the link can accept one, without removing it, so a write
    /// the radio refuses can be retried. Stages an owed grant and releases data within credit.
    public mutating func peekFragment() -> Data? {
        stageGrant()
        releaseData()
        return outbox.peek()
    }

    /// Removes `fragment` after the radio accepted it. Returns false, removing nothing, if it
    /// is not the fragment `peekFragment()` would return now.
    @discardableResult
    public mutating func commitFragment(_ fragment: Data) -> Bool {
        guard let head = outbox.peek(), head == fragment, let taken = outbox.next() else { return false }
        let flags = taken[taken.startIndex]
        if flags & 0x3F == BLEChannel.data.rawValue {
            let header = flags & 0x80 != 0 ? BLEFragmenter.firstHeaderLength : BLEFragmenter.continuationHeaderLength
            dataBytesSent += UInt64(taken.count - header)
            if outbox.queuedDataBytes == 0 { releasedEnqueuedAt = nil }
        } else {
            controlBytesSent += UInt64(taken.count)
        }
        return true
    }

    /// `peekFragment()` and `commitFragment(_:)` together, for links that never refuse a write
    /// they said they could take.
    public mutating func nextFragment() -> Data? {
        guard let fragment = peekFragment() else { return nil }
        commitFragment(fragment)
        return fragment
    }

    // MARK: Receiving

    /// Accepts one fragment from the link.
    public mutating func receive(_ fragment: Data, now: TimeInterval) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        do {
            if reassembler.expire(now: now).contains(.data) { throw BLEFlowError.partialDataExpired }
            if let flags = fragment.first, flags & 0x3F == BLEChannel.control.rawValue {
                controlBytesReceived += UInt64(fragment.count)
            }
            guard case let (channel, message)? = try reassembler.accept(fragment, now: now) else { return nil }
            switch channel {
            case .control: return try acceptControl(message)
            case .data: return try acceptData(message)
            }
        } catch let error as BLEFlowError {
            fail(error)
            throw error
        } catch let error as BLEFramingError {
            fail(.framing(error))
            throw BLEFlowError.framing(error)
        }
    }

    /// The oldest unread data message. Reading returns its bytes to the peer as credit.
    public mutating func readData() -> Data? {
        guard let message = inbox.pop() else { return nil }
        unreadBytes -= message.count
        consumedTotal += UInt64(message.count)
        let window = UInt64(configuration.receiveWindow)
        let reclaimable = consumedTotal + window - advertisedLimit
        if reclaimable >= max(1, window / 4) || (unreadBytes == 0 && reclaimable > 0) {
            grantOwed = true
        }
        return message
    }

    public func metrics(now: TimeInterval) -> BLEFlowMetrics {
        var oldest = releasedEnqueuedAt
        if let head = pending.first { oldest = min(oldest ?? head.enqueuedAt, head.enqueuedAt) }
        return BLEFlowMetrics(queuedDataBytes: pendingBytes + outbox.queuedDataBytes,
                              oldestQueuedAge: oldest.map { max(0, now - $0) } ?? 0,
                              dataBytesSent: dataBytesSent,
                              dataBytesReceived: dataBytesReceived,
                              controlBytesSent: controlBytesSent,
                              controlBytesReceived: controlBytesReceived,
                              creditStalls: creditStalls,
                              isCreditStalled: stalled,
                              availableCredit: creditLimit - sentTotal,
                              unreadDataBytes: unreadBytes,
                              grantsSent: grantsSent,
                              grantsReceived: grantsReceived)
    }

    // MARK: Internals

    private mutating func append(_ message: Data, now: TimeInterval) {
        pending.push(Queued(message: message, enqueuedAt: now))
        pendingBytes += message.count
    }

    /// Plaintext grants are staged only in plaintext mode; sealed ones go through the caller.
    private mutating func stageGrant() {
        guard creditMode == .plaintext, grantOwed, failure == nil else { return }
        let limit = consumedTotal + UInt64(configuration.receiveWindow)
        guard limit > advertisedLimit else {
            grantOwed = false
            return
        }
        // A full control queue leaves the grant owed; the next offer retries it.
        guard (try? outbox.enqueue(BLECreditGrant(limit: limit).encoded(), on: .control)) == true else { return }
        advertisedLimit = limit
        grantOwed = false
        grantsSent += 1
    }

    private mutating func releaseData() {
        guard failure == nil, let head = pending.first else {
            stalled = false
            return
        }
        // One message in the outbox at a time keeps cancellation clean.
        guard outbox.queuedDataBytes == 0 else { return }
        let cost = UInt64(head.message.count)
        guard creditLimit - sentTotal >= cost else {
            if !stalled {
                stalled = true
                creditStalls += 1
            }
            return
        }
        guard (try? outbox.enqueue(head.message, on: .data)) == true else { return }
        _ = pending.pop()
        pendingBytes -= head.message.count
        sentTotal += cost
        releasedEnqueuedAt = head.enqueuedAt
        stalled = false
    }

    private mutating func acceptControl(_ message: Data) throws -> BLEFlowInbound? {
        guard let kind = message.first else { throw BLEFlowError.emptyControlEnvelope }
        switch kind {
        case BLEControlKind.application:
            guard message.count - 1 <= configuration.maximumControlMessageLength else {
                throw BLEFlowError.controlMessageTooLarge(message.count - 1)
            }
            return .control(Data(message.dropFirst()))
        case BLEControlKind.credit:
            let grant = try BLECreditGrant.decode(message)
            switch creditMode {
            case .awaitingAuthentication:
                // Unauthenticated: an older peer's initial grant, or a forgery. Applied only if
                // negotiation finds an older peer; dropped under sealed credit.
                heldPlaintextLimit = max(heldPlaintextLimit ?? 0, grant.limit)
                return nil
            case .sealed:
                throw BLEFlowError.plaintextCreditRefused
            case .plaintext:
                guard grant.limit > creditLimit else { return nil }
                creditLimit = grant.limit
                grantsReceived += 1
                return .creditGranted
            }
        default:
            throw BLEFlowError.unknownControlKind(kind)
        }
    }

    private mutating func acceptData(_ message: Data) throws -> BLEFlowInbound? {
        guard !message.isEmpty else { throw BLEFlowError.emptyDataMessage }
        guard message.count <= configuration.maximumDataMessageLength else {
            throw BLEFlowError.dataMessageTooLarge(message.count)
        }
        // Checked against the latest grant this end staged; the peer holds that one or less.
        let total = receivedTotal + UInt64(message.count)
        guard total <= advertisedLimit else {
            throw BLEFlowError.creditExceeded(received: total, limit: advertisedLimit)
        }
        receivedTotal = total
        inbox.push(message)
        unreadBytes += message.count
        dataBytesReceived += UInt64(message.count)
        return .dataAvailable
    }

    private mutating func fail(_ error: BLEFlowError) {
        failure = error
        pending.removeAll()
        pendingBytes = 0
        stalled = false
        outbox.discardData()
        releasedEnqueuedAt = nil
    }
}
