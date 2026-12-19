import Foundation

/// Errors from the BLE flow layer. Any error thrown by `BLEFlowEndpoint.receive` leaves the
/// endpoint failed: credit accounting can no longer be trusted, so the caller tears the
/// link down and both ends `reset()` before data moves again.
public enum BLEFlowError: Error, Equatable, Sendable {
    case emptyDataMessage, dataMessageTooLarge(Int), controlMessageTooLarge(Int), emptyControlEnvelope
    case unknownControlKind(UInt8), creditMessageTooLarge(Int), malformedCreditMessage, unsupportedCreditVersion(UInt8)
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
    /// `sendSealedControl` / `queueSealedControl`: the sealed message is longer than the room
    /// reserved for it before sealing. Nothing was queued, but the seal spent a control-session
    /// nonce, so the caller must treat its control session as lost. The endpoint is not failed.
    case sealedControlTooLarge(Int)
    /// `queueSealedControl`: the control queue refused a sealed message although room was
    /// checked first, because the caller did not check (`canQueueControl`) or changed the queue
    /// in between. Nothing was queued; as above the control session is lost.
    case sealedControlNotQueued
}

/// Sizes of a control message sealed by Topspot's Noise control session (`SecureControl` in
/// TopspotSecurity): `[envelope kind:1][ciphertext:plaintext length][tag:16]`. TopspotCore cannot
/// import TopspotSecurity, so the figures are restated here; `BLECreditGrant.maximumSealedLength`
/// relies on the same envelope (1 + 10 + 16 = 27 bytes).
public enum BLESealedControl {
    public static let envelopeLength = 1
    public static let tagLength = 16
    /// Bytes sealing adds to a plaintext: 17.
    public static let overhead = envelopeLength + tagLength

    /// The length of the sealed control message, as passed to `sendControl` or reserved with
    /// `sendSealedControl`, for `plaintextLength` bytes of control plaintext:
    /// `plaintextLength + 1 + 16`. The flow layer then adds its own 1-byte `BLEControlKind`
    /// envelope and fragment headers; `BLEFlowEndpoint.controlWireLength(byteCount:)` counts those.
    public static func sealedLength(plaintextLength: Int) -> Int { max(0, plaintextLength) + overhead }
}

/// What `BLEFlowEndpoint.cutPendingData()` dropped. Every byte counted here was refunded to this
/// end's credit: the peer never counts a data message it did not receive whole.
public struct BLEDataCut: Equatable, Sendable {
    /// Payload bytes accepted from the application and never released to the link.
    public var droppedUnreleasedBytes: Int
    /// Payload bytes of the one message released to the link and not completely written.
    public var droppedReleasedBytes: Int
    /// Part of that message was already written. The peer holds a partial data message and must
    /// drop it with `discardInboundData()` at the boundary the apps agree on, or its next data
    /// fragment fails its endpoint (fail closed, never a spliced message).
    public var cutMessageInFlight: Bool

    public init(droppedUnreleasedBytes: Int = 0, droppedReleasedBytes: Int = 0, cutMessageInFlight: Bool = false) {
        self.droppedUnreleasedBytes = droppedUnreleasedBytes
        self.droppedReleasedBytes = droppedReleasedBytes
        self.cutMessageInFlight = cutMessageInFlight
    }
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
    case awaitingAuthentication, sealed, plaintext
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

    /// Kind, version, then the limit big-endian. Ten bytes fit `Data`'s inline storage, so the
    /// grant is written in place with no heap allocation (it was an array literal, then eight
    /// single-byte appends, each `insert` → `replaceSubrange`; EFFICIENCY.md, Data copy forms, #34).
    public func encoded() -> Data {
        var data = Data(count: Self.encodedLength)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            bytes[0] = BLEControlKind.credit
            bytes[1] = BLECreditGrant.version
            withUnsafeBytes(of: limit.bigEndian) { big in
                UnsafeMutableRawBufferPointer(rebasing: bytes[2..<Self.encodedLength]).copyMemory(from: big)
            }
        }
        return data
    }

    /// Size is checked before anything else is read. Bytes are read in place from `data`, which
    /// may be a slice not starting at index 0, with no array copy per grant (EFFICIENCY.md, Data
    /// copy forms, follow-ups).
    public static func decode(_ data: Data) throws -> BLECreditGrant {
        guard data.count <= encodedLength else { throw BLEFlowError.creditMessageTooLarge(data.count) }
        let start = data.startIndex
        guard data.count == encodedLength, data[start] == BLEControlKind.credit else {
            throw BLEFlowError.malformedCreditMessage
        }
        guard data[start + 1] == version else { throw BLEFlowError.unsupportedCreditVersion(data[start + 1]) }
        var limit: UInt64 = 0
        for index in (start + 2)..<(start + encodedLength) { limit = limit << 8 | UInt64(data[index]) }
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
        wireLength(length, maximumWriteLength: BLEFragmenter.minimumWriteLength)
    }

    /// Exact fragment bytes `BLEFragmenter` produces for an `length`-byte message at
    /// `maximumWriteLength` (at least `BLEFragmenter.minimumWriteLength`): the message, a 4-byte
    /// header on the first fragment and a 2-byte header on each continuation.
    static func wireLength(_ length: Int, maximumWriteLength: Int) -> Int {
        BLEFragmenter.wireLength(length, maximumWriteLength: max(BLEFragmenter.minimumWriteLength, maximumWriteLength))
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
/// Only one data message is in the outbox at a time, so `cancelPendingData()` never cuts a
/// message in half on the wire and never loses credit. `cutPendingData()` also drops that
/// message, written in part or not, for a data session that is being abandoned; see there.
///
/// Room before sealing (B2.4): a sealed control message spends a Noise nonce, so it must never
/// be dropped for want of queue room after sealing. `canQueueControl(byteCount:)` answers the
/// question exactly before sealing, and `sendSealedControl(maximumLength:seal:)` checks, seals
/// and queues in one step, as sealed grants do.
public struct BLEFlowEndpoint: Sendable {
    public let configuration: BLEFlowConfiguration

    private struct Queued: Sendable {
        var message: Data
        var enqueuedAt: TimeInterval
    }

    private var outbox: BLEOutbox
    /// One reassembler per channel, so a data boundary can drop a partial data message
    /// (`discardInboundData()`) without touching a partial control message. Each holds only its
    /// own channel; together they behave as one `BLEReassembler` keyed by channel.
    private var controlReassembler: BLEReassembler
    private var dataReassembler: BLEReassembler

    // Credit mode.
    private let initialCreditMode: BLECreditMode
    public private(set) var creditMode: BLECreditMode
    /// Highest grant received before negotiation, applied only if negotiation allows it.
    private var heldPlaintextLimit: UInt64?
    private var heldSealedLimit: UInt64?

    // Sending half.
    private var pending = BLEQueue<Queued>()
    private var pendingBytes = 0
    private var releasedEnqueuedAt: TimeInterval?
    /// Payload bytes of the message in the outbox (0 if none), counted in `sentTotal` at release.
    private var releasedLength = 0
    /// At least one fragment of that message has been committed to the link.
    private var releasedWritten = false
    private var sentTotal: UInt64 = 0
    private var creditLimit: UInt64 = 0
    private var stalled = false

    // Receiving half.
    private var inbox = BLEQueue<Data>()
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
        let reassemblyBound = max(configuration.maximumDataMessageLength, configuration.maximumControlMessageLength + 1)
        controlReassembler = BLEReassembler(maximumMessageLength: reassemblyBound, maximumAge: configuration.reassemblyTimeout)
        dataReassembler = BLEReassembler(maximumMessageLength: reassemblyBound, maximumAge: configuration.reassemblyTimeout)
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
        if !sealed, heldSealedLimit != nil { throw failing(.sealedCreditRefused) }
        creditMode = sealed ? .sealed : .plaintext
        heldPlaintextLimit = nil
        heldSealedLimit = nil
        guard let limit = heldLimit else { return nil }
        return raiseCredit(to: limit)
    }

    /// In sealed mode, the grant this end owes the peer now, for the caller to seal in the
    /// control session and pass to `queueSealedGrant(_:sealed:)` straight away. nil when none
    /// is owed, in any other mode, after a failure, or while the control queue lacks room for
    /// a sealed grant (it stays owed; ask again on the next offer).
    public mutating func sealedGrantDue() -> BLECreditGrant? {
        guard let limit = grantDue(in: .sealed) else { return nil }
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
        let current = grantCeiling
        guard creditMode == .sealed, grant.limit > advertisedLimit, grant.limit <= current else {
            throw failing(.sealedCreditRefused)
        }
        guard sealed.count <= BLECreditGrant.maximumSealedLength else {
            throw failing(.sealedCreditTooLarge(sealed.count))
        }
        guard (try? enqueueApplicationControl(sealed)) == true else { throw failing(.sealedCreditRefused) }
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
            return try applyGrant(BLECreditGrant.decode(plaintext), sealed: true)
        } catch let error as BLEFlowError {
            throw failing(error)
        }
    }

    // MARK: Sending

    /// Send-buffer room left for data, in payload bytes.
    public var freeSendBufferBytes: Int { failure == nil ? configuration.sendBufferLimit - pendingBytes : 0 }

    /// Queues one data message. Returns false, queuing nothing, when the send buffer is full.
    @discardableResult
    public mutating func enqueueData(_ message: Data, now: TimeInterval) throws -> Bool {
        if let failure { throw failure }
        try checkDataMessage(message)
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
    /// control queue is full. A message that is sealed before this call should check room
    /// first (`canQueueControl(byteCount:)`) or use `sendSealedControl(maximumLength:seal:)`.
    @discardableResult
    public mutating func sendControl(_ message: Data) throws -> Bool {
        guard message.count <= configuration.maximumControlMessageLength else {
            throw BLEFlowError.controlMessageTooLarge(message.count)
        }
        return try enqueueApplicationControl(message)
    }

    // MARK: Control room (B2.4)

    /// Control-queue bytes (fragment bytes, headers included) still free.
    public var freeControlQueueBytes: Int { configuration.controlQueueLimit - outbox.queuedControlBytes }

    /// Fragment bytes a `byteCount`-byte control message (as passed to `sendControl`) takes in
    /// the control queue at the current write length: `BLEFragmenter` framing of the message plus
    /// its 1-byte `BLEControlKind` envelope. For a sealed message, `byteCount` is
    /// `BLESealedControl.sealedLength(plaintextLength:)`.
    public func controlWireLength(byteCount: Int) -> Int {
        BLEFlowConfiguration.wireLength(1 + max(0, byteCount), maximumWriteLength: outbox.maximumWriteLength)
    }

    /// Whether `sendControl` would queue a `byteCount`-byte message now: exactly, not a
    /// bound. Cheap (arithmetic only), so a caller can ask before sealing and spend no Noise
    /// nonce on a message the queue would refuse. False for a message over
    /// `maximumControlMessageLength`, which `sendControl` refuses by throwing. Holds until the
    /// queue or the write length changes; nothing in this endpoint changes either on its own.
    public func canQueueControl(byteCount: Int) -> Bool {
        guard byteCount >= 0, byteCount <= configuration.maximumControlMessageLength else { return false }
        return controlWireLength(byteCount: byteCount) <= freeControlQueueBytes
    }

    /// Checks room for a sealed control message of up to `maximumLength` bytes, then calls
    /// `seal` and queues what it returns ahead of all data, with nothing in between: the
    /// pattern sealed credit grants use, for application control. Returns false, without
    /// calling `seal`, when there is no room (backpressure: nothing was spent, try later), and
    /// false when `seal` returns nil (it sealed nothing, by contract). Throws
    /// `controlMessageTooLarge` before sealing if `maximumLength` can never fit; rethrows what
    /// `seal` throws, queuing nothing; and throws `sealedControlTooLarge` if the sealed message
    /// is longer than `maximumLength`, queuing nothing. No room stays reserved after any outcome.
    /// `seal` must not use this endpoint.
    @discardableResult
    public mutating func sendSealedControl(maximumLength: Int, seal: () throws -> Data?) throws -> Bool {
        guard maximumLength <= configuration.maximumControlMessageLength else {
            throw BLEFlowError.controlMessageTooLarge(maximumLength)
        }
        guard canQueueControl(byteCount: maximumLength) else { return false }
        guard let sealed = try seal() else { return false }
        try queueSealedControl(sealed, reservedLength: maximumLength)
        return true
    }

    /// The second half of `sendSealedControl`, for an adapter that must run the sealing
    /// closure outside its own access to this endpoint: queues `sealed`, which the caller sealed
    /// right after `canQueueControl(byteCount: reservedLength)` returned true, with no change to
    /// this endpoint in between. Throws `sealedControlTooLarge` if `sealed` is longer than
    /// `reservedLength`, and `sealedControlNotQueued` if the queue refuses it anyway; either way
    /// nothing is queued and the caller's control session is lost (a nonce was spent).
    public mutating func queueSealedControl(_ sealed: Data, reservedLength: Int) throws {
        guard sealed.count <= reservedLength, sealed.count <= configuration.maximumControlMessageLength else {
            throw BLEFlowError.sealedControlTooLarge(sealed.count)
        }
        guard (try? enqueueApplicationControl(sealed)) == true else { throw BLEFlowError.sealedControlNotQueued }
    }

    // MARK: Cancelling data

    /// Drops data not yet released to the link and returns its size. A message already being
    /// written finishes, so the peer's reassembly and both credit counts stay consistent.
    @discardableResult
    public mutating func cancelPendingData() -> Int { dropUnreleased() }

    /// Ends this end's outgoing data stream at a boundary, for a data session being abandoned
    /// while the link stays up (B2.4): nothing written after this call belongs to the old
    /// session. Drops every data byte not yet on the link: unreleased data, and the released
    /// message even if part of it was already written. Control fragments, sealed grants
    /// included, are never touched, and nothing else changes (credit mode, control queue).
    ///
    /// Credit stays consistent with the peer, which counts a data message only when it has
    /// arrived whole: the released message's bytes are refunded to this end's credit
    /// (`availableCredit` rises by `droppedReleasedBytes`), and unreleased bytes never consumed
    /// any. Granted-but-unsent credit is therefore kept, not returned or lost: grants are
    /// cumulative limits, so it simply carries the next data session's first bytes. Credit this
    /// end granted the peer is untouched. `dataBytesSent` still counts what was already written.
    ///
    /// If `cutMessageInFlight` is true the peer holds the first part of a message whose rest
    /// will never come. Both apps must agree on a boundary in the ordered link, normally a
    /// control message this end queues after the cut: the peer calls `discardInboundData()`
    /// when it reads that message, before any later data fragment. A peer that does not fails
    /// its endpoint on the next data fragment (`interleavedMessage`) or when the partial ages
    /// out (`partialDataExpired`): detected and fail closed, never a spliced message. So the
    /// boundary must follow the cut within `reassemblyTimeout`; where no boundary will follow
    /// (a data path that simply failed), use `cancelPendingData()`, which lets the message in
    /// flight finish. After a failure there is nothing left to cut; the result is empty.
    @discardableResult
    public mutating func cutPendingData() -> BLEDataCut {
        guard failure == nil else { return BLEDataCut() }
        var cut = BLEDataCut(droppedUnreleasedBytes: dropUnreleased())
        if outbox.queuedDataBytes > 0 {
            cut.droppedReleasedBytes = releasedLength
            cut.cutMessageInFlight = releasedWritten
            sentTotal -= UInt64(releasedLength)
            outbox.discardData()
        }
        clearReleased()
        return cut
    }

    /// The receiving half of a data boundary: drops a partly received data message and every
    /// received data message the application has not read, and returns their size. Unread
    /// messages count as read, so their credit goes back to the peer (a grant becomes owed, as
    /// after `readData()`); a partial message never counted against credit on either end once
    /// the peer cut it. Call it exactly where the peer's boundary falls in the ordered link
    /// (see `cutPendingData()`): a data fragment of the old session that arrives later fails the
    /// endpoint or reaches the new data session, which refuses it. A partial control message is
    /// never touched. A failed endpoint stays failed.
    @discardableResult
    public mutating func discardInboundData() -> Int {
        let partial = dataReassembler.bufferedBytes
        dataReassembler.reset()
        let unread = unreadBytes
        inbox.removeAll()
        unreadBytes = 0
        if unread > 0 { consumed(unread) }
        return partial + unread
    }

    /// The fragment to write when the link can accept one, without removing it, so a write
    /// the radio refuses can be retried. Stages an owed grant and releases data within credit.
    public mutating func peekFragment() -> Data? {
        stageGrant()
        releaseData()
        return outbox.peek()
    }

    /// Removes `fragment` after the radio accepted it. Returns false, removing nothing, if it
    /// is not the fragment `peekFragment()` would return now. The head is compared in place,
    /// not copied out of the outbox first (#49).
    @discardableResult
    public mutating func commitFragment(_ fragment: Data) -> Bool {
        guard outbox.headEquals(fragment) else { return false }
        commitHead()
        return true
    }

    /// `peekFragment()` and `commitFragment(_:)` together, for links that never refuse a write
    /// they said they could take. The head `peekFragment()` would return is moved out of the
    /// outbox and returned: no copy of it to return and a second to drop (#48).
    public mutating func nextFragment() -> Data? {
        stageGrant()
        releaseData()
        return commitHead()
    }

    /// Removes the outbox's head fragment, counts it as written and returns it.
    @discardableResult
    private mutating func commitHead() -> Data? {
        guard case let (taken, isControl)? = outbox.take() else { return nil }
        if isControl {
            controlBytesSent += UInt64(taken.count)
            return taken
        }
        // The data queue holds the fragments of the one released message, and its head is that
        // message's first fragment (flags 0x80, a 4-byte header) exactly while none of them has
        // been committed, which is `!releasedWritten`: cleared at release and when the message
        // is written or dropped, set below (#50; asserted in debug builds).
        assert((taken[taken.startIndex] & 0x80 != 0) == !releasedWritten)
        let header = releasedWritten ? BLEFragmenter.continuationHeaderLength : BLEFragmenter.firstHeaderLength
        dataBytesSent += UInt64(taken.count - header)
        if outbox.queuedDataBytes == 0 { clearReleased() } else { releasedWritten = true }
        return taken
    }

    // MARK: Receiving

    /// Accepts one fragment from the link.
    public mutating func receive(_ fragment: Data, now: TimeInterval) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        do {
            // `expire(now:)` on both without building its arrays: `dropExpired` drops the same
            // partials and answers `expire(now:).contains(.data)`.
            controlReassembler.dropExpired(now: now)
            if dataReassembler.dropExpired(now: now) { throw BLEFlowError.partialDataExpired }
            // The fragment's bytes are read once, for routing and reassembly. Data fragments go to
            // the data reassembler; everything else, including empty fragments and unknown
            // channels, to the control one, which rejects them as before. Both were just expired
            // at `now`, so `accept`'s own expiry pass is skipped.
            let accepted = try fragment.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> (BLEChannel, Data)? in
                let channelBits = bytes.first.map { $0 & 0x3F }
                if channelBits == BLEChannel.control.rawValue { controlBytesReceived += UInt64(bytes.count) }
                return try channelBits == BLEChannel.data.rawValue
                    ? dataReassembler.accept(bytes: bytes, now: now) : controlReassembler.accept(bytes: bytes, now: now)
            }
            guard case let (channel, message)? = accepted else { return nil }
            switch channel {
            case .control: return try acceptControl(message)
            case .data: return try acceptData(message)
            }
        } catch let error as BLEFlowError {
            throw failing(error)
        } catch let error as BLEFramingError {
            throw failing(.framing(error))
        }
    }

    /// The oldest unread data message. Reading returns its bytes to the peer as credit.
    public mutating func readData() -> Data? {
        guard let message = inbox.pop() else { return nil }
        unreadBytes -= message.count
        consumed(message.count)
        return message
    }

    public func metrics(now: TimeInterval) -> BLEFlowMetrics {
        var oldest = releasedEnqueuedAt
        if let head = pending.first { oldest = min(oldest ?? head.enqueuedAt, head.enqueuedAt) }
        return BLEFlowMetrics(queuedDataBytes: pendingBytes + outbox.queuedDataBytes,
                              oldestQueuedAge: oldest.map { max(0, now - $0) } ?? 0,
                              dataBytesSent: dataBytesSent, dataBytesReceived: dataBytesReceived,
                              controlBytesSent: controlBytesSent, controlBytesReceived: controlBytesReceived,
                              creditStalls: creditStalls, isCreditStalled: stalled,
                              availableCredit: creditLimit - sentTotal, unreadDataBytes: unreadBytes,
                              grantsSent: grantsSent, grantsReceived: grantsReceived)
    }

    // MARK: Internals

    /// The cumulative limit this end can grant now: everything read plus the receive window.
    private var grantCeiling: UInt64 { consumedTotal + UInt64(configuration.receiveWindow) }

    /// Counts `count` received bytes as read and owes a grant once enough credit is reclaimable.
    private mutating func consumed(_ count: Int) {
        consumedTotal += UInt64(count)
        let window = UInt64(configuration.receiveWindow)
        let reclaimable = grantCeiling - advertisedLimit
        if reclaimable >= max(1, window / 4) || (unreadBytes == 0 && reclaimable > 0) {
            grantOwed = true
        }
    }

    /// The limit owed to the peer when grants travel in `mode`, or nil (none owed, another
    /// mode, or failed). A grant owed but no higher than the last one is no longer owed.
    private mutating func grantDue(in mode: BLECreditMode) -> UInt64? {
        // `grantOwed` first: false on almost every offer of a sending end (#51).
        guard grantOwed, creditMode == mode, failure == nil else { return nil }
        let limit = grantCeiling
        guard limit > advertisedLimit else {
            grantOwed = false
            return nil
        }
        return limit
    }

    /// Plaintext grants are staged only in plaintext mode; sealed ones go through the caller.
    private mutating func stageGrant() {
        // A full control queue leaves the grant owed; the next offer retries it.
        guard let limit = grantDue(in: .plaintext),
              (try? outbox.enqueue(BLECreditGrant(limit: limit).encoded(), on: .control)) == true else { return }
        advertisedLimit = limit
        grantOwed = false
        grantsSent += 1
    }

    /// Applies a grant from the peer, received `sealed` (opened by the control session) or as a
    /// plaintext flow message. Before negotiation it is unauthenticated, an older peer's initial
    /// grant or a forgery, so it is only held, and applied if negotiation allows it. Afterwards a
    /// grant that travelled the other way than the negotiated mode fails the endpoint.
    private mutating func applyGrant(_ grant: BLECreditGrant, sealed: Bool) throws -> BLEFlowInbound? {
        if creditMode == .awaitingAuthentication {
            if sealed { heldSealedLimit = max(heldSealedLimit ?? 0, grant.limit) }
            else { heldPlaintextLimit = max(heldPlaintextLimit ?? 0, grant.limit) }
            return nil
        }
        guard creditMode == (sealed ? BLECreditMode.sealed : .plaintext) else {
            throw sealed ? BLEFlowError.sealedCreditRefused : BLEFlowError.plaintextCreditRefused
        }
        return raiseCredit(to: grant.limit)
    }

    /// Cumulative limits: a repeated or lower grant changes nothing.
    private mutating func raiseCredit(to limit: UInt64) -> BLEFlowInbound? {
        guard limit > creditLimit else { return nil }
        creditLimit = limit
        grantsReceived += 1
        return .creditGranted
    }

    /// Queues `[BLEControlKind.application][message]` ahead of all data, the envelope allocated
    /// once at its final size.
    private mutating func enqueueApplicationControl(_ message: Data) throws -> Bool {
        var envelope = Data(capacity: 1 + message.count)
        // The kind byte through the pointer append, not `append(_: UInt8)` (`insert` →
        // `replaceSubrange` with a `CollectionOfOne`; EFFICIENCY.md, Data copy forms, #32).
        var kind = BLEControlKind.application
        envelope.append(&kind, count: 1)
        envelope.append(message)
        return try outbox.enqueue(envelope, on: .control)
    }

    private func checkDataMessage(_ message: Data) throws {
        guard !message.isEmpty else { throw BLEFlowError.emptyDataMessage }
        guard message.count <= configuration.maximumDataMessageLength else {
            throw BLEFlowError.dataMessageTooLarge(message.count)
        }
    }

    private mutating func append(_ message: Data, now: TimeInterval) {
        pending.push(Queued(message: message, enqueuedAt: now))
        pendingBytes += message.count
    }

    /// Drops data not yet released to the link, returning its size.
    private mutating func dropUnreleased() -> Int {
        let dropped = pendingBytes
        pending.removeAll()
        pendingBytes = 0
        stalled = false
        return dropped
    }

    /// Forgets the released message once it is fully written or dropped.
    private mutating func clearReleased() {
        releasedEnqueuedAt = nil
        releasedLength = 0
        releasedWritten = false
    }

    private mutating func releaseData() {
        // One message in the outbox at a time keeps cancellation clean. Checked first (#51): it
        // ends the offer of every fragment of a message but its last. `stalled` is then already
        // false, since it is set only below, with no data in the outbox, and cleared by every
        // release, so skipping the clearing below changes nothing (asserted in debug builds).
        guard outbox.queuedDataBytes == 0 else {
            assert(!stalled)
            return
        }
        guard failure == nil, let head = pending.first else {
            stalled = false
            return
        }
        let cost = UInt64(head.message.count)
        guard creditLimit - sentTotal >= cost else {
            if !stalled { creditStalls += 1 }  // counted once per stall
            stalled = true
            return
        }
        guard (try? outbox.enqueue(head.message, on: .data)) == true else { return }
        _ = pending.pop()
        pendingBytes -= head.message.count
        sentTotal += cost
        releasedEnqueuedAt = head.enqueuedAt
        releasedLength = head.message.count
        releasedWritten = false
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
            return try applyGrant(BLECreditGrant.decode(message), sealed: false)
        default:
            throw BLEFlowError.unknownControlKind(kind)
        }
    }

    private mutating func acceptData(_ message: Data) throws -> BLEFlowInbound? {
        try checkDataMessage(message)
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

    /// Fails the endpoint (see `failure`) and returns `error` for the caller to throw.
    private mutating func failing(_ error: BLEFlowError) -> BLEFlowError {
        failure = error
        _ = dropUnreleased()
        outbox.discardData()
        clearReleased()
        return error
    }
}
