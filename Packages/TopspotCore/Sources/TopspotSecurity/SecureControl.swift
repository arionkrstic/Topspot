import Crypto
import Foundation
import TopspotCore

/// Long-term device identity. The private key lives in the Keychain on device (adapter
/// still to be written); tests create keys in memory.
public struct DeviceIdentity {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey
    public init(privateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) {
        self.privateKey = privateKey
    }
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }
    public var peerID: PeerID { Self.peerID(for: publicKey) }

    /// A local label for a paired device's key. Never sent over the air.
    public static func peerID(for publicKey: Data) -> PeerID {
        PeerID(SHA256.hash(data: publicKey).prefix(16).map { String(format: "%02x", $0) }.joined())
    }
}

public enum SecureControlError: Error, Equatable, Sendable {
    case notEstablished
    case unexpectedMessage
    case unknownPeer
    case handshakeFailed
    case decryptFailed
}

/// Envelope on the BLE control channel: `[kind:1][body]`. Only the two handshake
/// messages travel unencrypted; everything after is a sealed Noise transport message.
enum SecureEnvelope: UInt8 {
    case handshakeFirst = 1
    case handshakeSecond = 2
    case sealed = 3
}

public let topspotPrologue = Data("topspot-v1".utf8)

/// The Mac's encrypted control channel to one paired iPhone.
public struct SecureControlInitiator {
    public let peer: PeerID
    private var handshake: NoiseKKHandshake
    private var transport: NoiseTransport?

    public init(identity: DeviceIdentity, peerPublicKey: Data,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        peer = DeviceIdentity.peerID(for: peerPublicKey)
        handshake = try NoiseKKHandshake(role: .initiator, localStatic: identity.privateKey,
                                         remoteStatic: peerPublicKey, prologue: topspotPrologue, ephemeral: ephemeral)
    }

    public var isEstablished: Bool { transport != nil }
    public var sessionHash: Data? { transport?.handshakeHash }

    /// First bytes to write on the control characteristic.
    public mutating func start() throws -> Data {
        Data([SecureEnvelope.handshakeFirst.rawValue]) + (try handshake.writeFirst())
    }

    /// Feeds one complete control message. Returns decrypted control bytes once the
    /// session is established, or nil for the handshake reply.
    public mutating func receive(_ bytes: Data) throws -> Data? {
        guard let kindByte = bytes.first, let kind = SecureEnvelope(rawValue: kindByte) else {
            throw SecureControlError.unexpectedMessage
        }
        let body = Data(bytes.dropFirst())
        switch (kind, transport) {
        case (.handshakeSecond, nil):
            do {
                let (_, established) = try handshake.readSecond(body)
                transport = established
                return nil
            } catch {
                throw SecureControlError.handshakeFailed
            }
        case (.sealed, .some):
            do { return try transport!.open(body) } catch { throw SecureControlError.decryptFailed }
        default:
            throw SecureControlError.unexpectedMessage
        }
    }

    public mutating func seal(_ controlBytes: Data) throws -> Data {
        guard transport != nil else { throw SecureControlError.notEstablished }
        return Data([SecureEnvelope.sealed.rawValue]) + (try transport!.seal(controlBytes))
    }
}

/// The iPhone's encrypted control channel for whichever paired client connects. KK needs
/// the initiator's key before reading message 1; rather than send an identifier that
/// would let others track the Mac, the gateway tries each paired key in turn.
public struct SecureControlResponder {
    private let identity: DeviceIdentity
    private let pairedKeys: [Data]
    private var transport: NoiseTransport?
    public private(set) var peer: PeerID?

    public init(identity: DeviceIdentity, pairedPublicKeys: [Data]) {
        self.identity = identity
        pairedKeys = pairedPublicKeys
    }

    public var isEstablished: Bool { transport != nil }
    public var sessionHash: Data? { transport?.handshakeHash }

    /// Feeds one complete control message. Returns `.reply` for the handshake answer,
    /// `.control` for decrypted control bytes.
    public enum Output: Equatable {
        case reply(Data)
        case control(Data)
    }

    public mutating func receive(_ bytes: Data) throws -> Output {
        guard let kindByte = bytes.first, let kind = SecureEnvelope(rawValue: kindByte) else {
            throw SecureControlError.unexpectedMessage
        }
        let body = Data(bytes.dropFirst())
        switch (kind, transport) {
        case (.handshakeFirst, nil):
            for key in pairedKeys {
                guard var attempt = try? NoiseKKHandshake(role: .responder, localStatic: identity.privateKey,
                                                         remoteStatic: key, prologue: topspotPrologue),
                      (try? attempt.readFirst(body)) != nil else { continue }
                let (reply, established) = try attempt.writeSecond()
                transport = established
                peer = DeviceIdentity.peerID(for: key)
                return .reply(Data([SecureEnvelope.handshakeSecond.rawValue]) + reply)
            }
            throw SecureControlError.unknownPeer
        case (.sealed, .some):
            do { return .control(try transport!.open(body)) } catch { throw SecureControlError.decryptFailed }
        default:
            throw SecureControlError.unexpectedMessage
        }
    }

    public mutating func seal(_ controlBytes: Data) throws -> Data {
        guard transport != nil else { throw SecureControlError.notEstablished }
        return Data([SecureEnvelope.sealed.rawValue]) + (try transport!.seal(controlBytes))
    }
}
