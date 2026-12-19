import Crypto
import Foundation
import TopspotCore

/// The full byte-level protocol of one stream data link (peer Wi-Fi or USB): a framed
/// Noise KK handshake bound to the control session (`DataLinkBinding`), then sealed
/// records. Pure state, no I/O: feed received bytes in, write `takeOutput()` out. The
/// Network.framework and USB adapters are thin wrappers around this.
public struct SecureStreamSession {
    private enum Phase {
        case initiatorAwaitingReply(SecureDataInitiator)
        case responderAwaitingFirst(SecureDataResponder)
        case established(SealedRecordCodec)
        case failed
    }

    public let transport: TransportKind
    private var phase: Phase
    private var inbound = Data()
    private var output = Data()
    public static let maximumHandshakeMessage = 1024

    /// Client side (the Mac): writes the first handshake message immediately.
    public init(initiator identity: DeviceIdentity, gatewayKey: Data, sessionHash: Data, transport: TransportKind) throws {
        var initiator = try SecureDataInitiator(identity: identity, peerPublicKey: gatewayKey,
                                                sessionHash: sessionHash, transport: transport)
        self.transport = transport
        output = Self.frame(try initiator.start())
        phase = .initiatorAwaitingReply(initiator)
    }

    /// Gateway side (the iPhone): accepts only the client, session and transport it armed.
    public init(responder identity: DeviceIdentity, clientKey: Data, sessionHash: Data, armed transport: TransportKind) throws {
        self.transport = transport
        phase = .responderAwaitingFirst(try SecureDataResponder(identity: identity, clientPublicKey: clientKey,
                                                                 sessionHash: sessionHash, armed: transport))
    }

    public var isEstablished: Bool {
        if case .established = phase { return true }
        return false
    }

    /// Bytes to write to the stream now.
    public mutating func takeOutput() -> Data {
        defer { output = Data() }
        return output
    }

    /// Queues application bytes. Only after the handshake; nothing is sent in the clear.
    public mutating func send(_ plaintext: Data) throws {
        guard case .established(var codec) = phase else { throw DataLinkError.notBound }
        output.append(try codec.encode(plaintext))
        phase = .established(codec)
    }

    /// Feeds received bytes. Returns application bytes from complete records. Any
    /// failure leaves the session failed; the caller closes the stream.
    public mutating func receive(_ bytes: Data) throws -> [Data] {
        do {
            return try process(bytes)
        } catch {
            phase = .failed
            throw error
        }
    }

    private mutating func process(_ bytes: Data) throws -> [Data] {
        switch phase {
        case .failed:
            throw DataLinkError.wrongState
        case .established(var codec):
            let records = try codec.decode(bytes)
            phase = .established(codec)
            return records
        case .initiatorAwaitingReply(var initiator):
            inbound.append(bytes)
            guard let message = try takeFrame() else { return [] }
            let link = try initiator.finish(message)
            phase = .established(SealedRecordCodec(link: link))
            return try passRemainder()
        case .responderAwaitingFirst(var responder):
            inbound.append(bytes)
            guard let message = try takeFrame() else { return [] }
            let (reply, link) = try responder.accept(message)
            output.append(Self.frame(reply))
            phase = .established(SealedRecordCodec(link: link))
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
