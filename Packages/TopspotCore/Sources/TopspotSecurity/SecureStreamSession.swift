import Crypto
import Foundation
import TopspotCore

/// The full byte-level protocol of one stream data link (peer Wi-Fi, USB or BLE data): a
/// framed Noise KK handshake bound to the control session (`DataLinkBinding`), one key
/// confirmation from the client, then sealed records. Pure state, no I/O: feed received
/// bytes in, write `takeOutput()` out. The Network.framework and USB adapters are thin
/// wrappers around this.
///
/// Wire (version 2, `DataLinkBinding.label`):
///
///     client -> gateway   [length:2][KK message 1]
///     gateway -> client   [length:2][KK message 2]
///     client -> gateway   [length:2][sealed DataLinkConfirmation.record]   (first record)
///     both ways           [length:2][sealed record] ...
///
/// Readiness (`isEstablished`): the client (initiator, the Mac) is ready once message 2
/// verifies, and queues the confirmation in the same step, ahead of anything it sends.
/// The gateway (responder, the iPhone) is ready only once the confirmation opens as the
/// first record; anything else first fails the session. A replayed message 1 is still
/// answered, but the gateway never becomes ready on it, so it never counts a dead link
/// bound (SECURITY gap 11). Records that arrive in the same read as the confirmation are
/// returned from that read.
///
/// Nothing is sent before readiness: `send` throws `notBound` on a gateway that has not
/// seen the confirmation, so the gateway's first record (the resume record, D11) can only
/// follow it. Refusing rather than buffering keeps no unconfirmed state and fails loudly if
/// an app ever sends early; the apps send only after `.ready`.
///
/// Bounded wait: an owner may set `readyDeadline` on its own monotonic clock and call
/// `enforceDeadline(now:)` (or `receive(_:now:)`); a session not ready by then fails for
/// good with `DataLinkError.readyTimedOut`. `SecureConnection` does this with a timer.
public struct SecureStreamSession {
    private enum Phase {
        case initiatorAwaitingReply(SecureDataInitiator)
        case responderAwaitingFirst(SecureDataResponder)
        case responderAwaitingConfirmation
        case established
        case failed
    }

    public let transport: TransportKind
    private var phase: Phase
    /// The record codec, set when the handshake ends (`responderAwaitingConfirmation` and
    /// `established`) and dropped when the session fails. Kept outside `Phase` so that a read
    /// decodes in place (`codec!.decode`): with the codec in the enum's payload, every read copied
    /// it out (a retain of each key, the handshake hash and the receive buffer), cleared the enum
    /// (releasing them) so the buffer had one owner, and wrote it back.
    private var codec: SealedRecordCodec?
    private var inbound = Data()
    private var output = Data()
    public static let maximumHandshakeMessage = 1024

    /// The latest time, on the owner's monotonic clock, by which this end must be ready.
    /// `nil`: no bound. Checked only by `enforceDeadline(now:)` and `receive(_:now:)`.
    public var readyDeadline: TimeInterval?

    /// Client side (the Mac): writes the first handshake message immediately.
    /// - Parameter ephemeral: fresh per handshake. Only tests pass a fixed key.
    public init(initiator identity: DeviceIdentity, gatewayKey: Data, sessionHash: Data, transport: TransportKind,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        var initiator = try SecureDataInitiator(identity: identity, peerPublicKey: gatewayKey,
                                                sessionHash: sessionHash, transport: transport, ephemeral: ephemeral)
        self.transport = transport
        output = Self.frame(try initiator.start())
        phase = .initiatorAwaitingReply(initiator)
    }

    /// Gateway side (the iPhone): accepts only the client, session and transport it armed,
    /// and becomes ready only on that client's key confirmation.
    /// - Parameter ephemeral: fresh per handshake. Only tests pass a fixed key.
    public init(responder identity: DeviceIdentity, clientKey: Data, sessionHash: Data, armed transport: TransportKind,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        self.transport = transport
        phase = .responderAwaitingFirst(try SecureDataResponder(identity: identity, clientPublicKey: clientKey,
                                                                 sessionHash: sessionHash, armed: transport,
                                                                 ephemeral: ephemeral))
    }

    /// Ready for records: the client has read message 2; the gateway has also opened the
    /// client's key confirmation. Apps count the link bound only from here.
    public var isEstablished: Bool {
        if case .established = phase { return true }
        return false
    }

    /// The gateway answered a message 1 and waits for the key confirmation. For traces.
    public var isAwaitingConfirmation: Bool {
        if case .responderAwaitingConfirmation = phase { return true }
        return false
    }

    public var hasFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// Bytes to write to the stream now.
    public mutating func takeOutput() -> Data {
        defer { output = Data() }
        return output
    }

    /// Queues application bytes. Only once ready; nothing is sent in the clear, and the
    /// gateway sends nothing before the client's key confirmation.
    public mutating func send(_ plaintext: Data) throws {
        guard case .established = phase, var sealing = codec else { throw DataLinkError.notBound }
        // Sealed straight into `output` from a copy written back only on success, so a failed
        // multi-record send leaves `output` and the send counter unchanged. Nothing writes the
        // receive buffer while both copies exist, so it is shared, not copied.
        try sealing.encode(plaintext, appendingTo: &output)
        codec = sealing
    }

    /// Fails the session for good if it is not ready and `now` is at or past
    /// `readyDeadline`. Does nothing once ready or without a deadline.
    public mutating func enforceDeadline(now: TimeInterval) throws {
        if case .failed = phase { throw DataLinkError.wrongState }
        guard !isEstablished, let deadline = readyDeadline, now >= deadline else { return }
        phase = .failed
        codec = nil
        inbound = Data()
        output = Data()
        throw DataLinkError.readyTimedOut
    }

    /// `enforceDeadline(now:)`, then `receive(_:)`.
    public mutating func receive(_ bytes: Data, now: TimeInterval) throws -> [Data] {
        try enforceDeadline(now: now)
        return try receive(bytes)
    }

    /// Feeds received bytes. Returns application bytes from complete records. Any
    /// failure leaves the session failed; the caller closes the stream.
    public mutating func receive(_ bytes: Data) throws -> [Data] {
        do {
            return try process(bytes)
        } catch {
            phase = .failed
            codec = nil
            inbound = Data()
            output = Data()
            throw error
        }
    }

    private mutating func process(_ bytes: Data) throws -> [Data] {
        switch phase {
        case .failed:
            throw DataLinkError.wrongState
        case .established:
            // Decoded in place, so the receive buffer has one owner and nothing is copied or
            // retained per read. A throw leaves the session failed (`receive`).
            return try codec!.decode(bytes)
        case .responderAwaitingConfirmation:
            let records = try codec!.decode(bytes)
            guard let first = records.first else { return [] }
            guard first == DataLinkConfirmation.record else { throw DataLinkError.confirmationFailed }
            phase = .established
            return Array(records.dropFirst())
        case .initiatorAwaitingReply(var initiator):
            inbound.append(bytes)
            guard let message = try takeFrame() else { return [] }
            let link = try initiator.finish(message)
            var established = SealedRecordCodec(link: link)
            // The key confirmation goes out before anything the app sends after `.ready`.
            try established.encode(DataLinkConfirmation.record, appendingTo: &output)
            codec = established
            phase = .established
            return try passRemainder()
        case .responderAwaitingFirst(var responder):
            inbound.append(bytes)
            guard let message = try takeFrame() else { return [] }
            let (reply, link) = try responder.accept(message)
            output.append(Self.frame(reply))
            codec = SealedRecordCodec(link: link)
            phase = .responderAwaitingConfirmation
            // The client cannot seal anything before it reads the reply, so bytes after
            // message 1 in this read can only fail the confirmation.
            return try passRemainder()
        }
    }

    /// Records that arrived in the same read as the handshake.
    private mutating func passRemainder() throws -> [Data] {
        let rest = inbound
        inbound = Data()
        return rest.isEmpty ? [] : try process(rest)
    }

    /// `inbound` stays bounded without a check on its total: the declared length is at most
    /// `maximumHandshakeMessage`, so bytes accumulate across reads only while one frame is
    /// incomplete. Records that arrive in the same read as the reply go to the codec, which
    /// has its own bound; refusing them here broke links whose first read carried both.
    private mutating func takeFrame() throws -> Data? {
        guard inbound.count >= 2 else { return nil }
        let start = inbound.startIndex
        let length = Int(inbound[start]) << 8 | Int(inbound[start + 1])
        guard length <= Self.maximumHandshakeMessage else { throw NoiseError.messageTooLarge }
        guard inbound.count >= 2 + length else { return nil }
        let message = Data(inbound[(start + 2)..<(start + 2 + length)])
        inbound = Data(inbound[(start + 2 + length)...])
        return message
    }

    private static func frame(_ message: Data) -> Data {
        Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message
    }
}

/// A Bonjour TXT tag that lets the iPhone find the Mac's listener for this session
/// without publishing a stable device identifier. Derived from the control session's
/// handshake hash, which never crosses the air.
public enum PeerDiscoveryTag {
    public static func tag(sessionHash: Data) -> String {
        SHA256.hash(data: Data("topspot-bonjour-v1".utf8) + sessionHash).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
