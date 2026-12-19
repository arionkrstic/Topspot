import Crypto
import Foundation
import TopspotCore

/// Authenticates a data path (peer Wi-Fi, USB or a BLE data channel) and binds it to
/// the live BLE control session. The data link runs its own Noise KK handshake with the
/// paired keys, and its prologue commits to the control session's handshake hash and the
/// transport the gateway armed. A link from another session, another device or for a
/// transport that was not agreed fails the handshake, so a cable or a Wi-Fi peer alone
/// can never reach the proxy.
public enum DataLinkBinding {
    public static func prologue(sessionHash: Data, transport: TransportKind) -> Data {
        Data("topspot-data-v1".utf8) + Data([UInt8(sessionHash.count)]) + sessionHash + Data(transport.rawValue.utf8)
    }
}

public enum DataLinkError: Error, Equatable, Sendable {
    case notBound
    case wrongState
}

/// Client side: writes the first message, reads the reply, then seals records.
public struct SecureDataInitiator {
    public let transport: TransportKind
    private var handshake: NoiseKKHandshake
    public private(set) var link: NoiseTransport?

    public init(identity: DeviceIdentity, peerPublicKey: Data, sessionHash: Data, transport: TransportKind,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        self.transport = transport
        handshake = try NoiseKKHandshake(role: .initiator, localStatic: identity.privateKey, remoteStatic: peerPublicKey,
                                         prologue: DataLinkBinding.prologue(sessionHash: sessionHash, transport: transport),
                                         ephemeral: ephemeral)
    }

    public mutating func start() throws -> Data { try handshake.writeFirst() }

    public mutating func finish(_ reply: Data) throws -> NoiseTransport {
        guard link == nil else { throw DataLinkError.wrongState }
        let (_, established) = try handshake.readSecond(reply)
        link = established
        return established
    }
}

/// Gateway side: accepts a data link only for the client, session and transport it armed.
public struct SecureDataResponder {
    public let transport: TransportKind
    private var handshake: NoiseKKHandshake
    private var replied = false

    public init(identity: DeviceIdentity, clientPublicKey: Data, sessionHash: Data, armed transport: TransportKind) throws {
        self.transport = transport
        handshake = try NoiseKKHandshake(role: .responder, localStatic: identity.privateKey, remoteStatic: clientPublicKey,
                                         prologue: DataLinkBinding.prologue(sessionHash: sessionHash, transport: transport))
    }

    /// Reads the client's first message and returns the reply plus the bound link.
    /// Throws if the link belongs to another session, device or transport.
    public mutating func accept(_ first: Data) throws -> (Data, NoiseTransport) {
        guard !replied else { throw DataLinkError.wrongState }
        _ = try handshake.readFirst(first)
        replied = true
        return try handshake.writeSecond()
    }
}

/// Length-prefixed sealed records for stream transports: `[length:2][sealed record]`.
/// The decoder is incremental and bounded, and fails closed on any bad record.
public struct SealedRecordCodec {
    public static let maximumPlaintext = NoiseKK.maximumMessageLength - 16
    private var link: NoiseTransport
    private var buffer = Data()
    private var failed = false
    public let maximumBuffered: Int

    public init(link: NoiseTransport, maximumBuffered: Int = 4 * 65_537) {
        self.link = link
        self.maximumBuffered = maximumBuffered
    }

    public var bufferedBytes: Int { buffer.count }

    /// Splits plaintext into records no larger than the Noise limit.
    public mutating func encode(_ plaintext: Data) throws -> Data {
        var output = Data()
        var offset = plaintext.startIndex
        repeat {
            let end = plaintext.index(offset, offsetBy: min(Self.maximumPlaintext, plaintext.endIndex - offset))
            let sealed = try link.seal(Data(plaintext[offset..<end]))
            output.append(UInt8(sealed.count >> 8))
            output.append(UInt8(sealed.count & 0xFF))
            output.append(sealed)
            offset = end
        } while offset < plaintext.endIndex
        return output
    }

    /// Feeds received stream bytes; returns the plaintext of every complete record. The
    /// first bad record fails the decoder for good: a failed open does not advance the
    /// nonce, so without this a record after a rejected one could still be delivered.
    public mutating func decode(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw NoiseError.wrongState }
        do {
            return try decodeRecords(bytes)
        } catch {
            failed = true
            buffer = Data()
            throw error
        }
    }

    private mutating func decodeRecords(_ bytes: Data) throws -> [Data] {
        guard buffer.count + bytes.count <= maximumBuffered else { throw NoiseError.messageTooLarge }
        buffer.append(bytes)
        var records: [Data] = []
        while buffer.count >= 2 {
            let start = buffer.startIndex
            let length = Int(buffer[start]) << 8 | Int(buffer[start + 1])
            guard length >= 16 else { throw NoiseError.invalidMessage }
            guard buffer.count >= 2 + length else { break }
            let record = Data(buffer[(start + 2)..<(start + 2 + length)])
            buffer = Data(buffer[(start + 2 + length)...])
            records.append(try link.open(record))
        }
        return records
    }
}
