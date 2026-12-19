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
    /// The session's peer was removed from the allowed keys (`replaceAllowedKeys`). The
    /// session is over; drop the link and its data paths.
    case revoked
}

/// What `replaceAllowedKeys` did to the session, so the app can tear down what hangs off it.
public enum SessionRevocation: Equatable, Sendable {
    /// No session with a removed peer: nothing to do.
    case unaffected
    /// The established (or, for the Mac, starting) session with this peer ended. Close the
    /// control link, every data link bound to its session hash and the mux it carried.
    case ended(PeerID)
}

/// Envelope on the BLE control channel: `[kind:1][body]`. Only the two handshake
/// messages travel unencrypted; everything after is a sealed Noise transport message.
enum SecureEnvelope: UInt8 {
    case handshakeFirst = 1
    case handshakeSecond = 2
    case sealed = 3
}

public let topspotPrologue = Data("topspot-v1".utf8)

extension NoiseTransport {
    /// `[sealed][Noise message]`, sealed straight after the kind byte instead of concatenated.
    /// The envelope is allocated once at its final size (kind, message, tag; capped at the Noise
    /// limit, so an oversized message that `seal` refuses reserves no more than a valid one), so
    /// the sealed bytes land without the inline-to-heap move and regrowth a one-byte `Data` took.
    mutating func sealedEnvelope(_ controlBytes: Data) throws -> Data {
        var envelope = Data(capacity: 1 + min(controlBytes.count + NoiseKK.tagLength, NoiseKK.maximumMessageLength))
        // One byte through the pointer append: `Data` has no single-byte append of its own, so
        // `append(_: UInt8)` went `insert` → `replaceSubrange` with a `CollectionOfOne` (Data copy
        // forms, #33).
        var kind = SecureEnvelope.sealed.rawValue
        envelope.append(&kind, count: 1)
        try seal(controlBytes, appendingTo: &envelope)
        return envelope
    }
}

/// The Mac's encrypted control channel to one paired iPhone.
public struct SecureControlInitiator {
    public let peer: PeerID
    private let peerPublicKey: Data
    private var handshake: NoiseKKHandshake
    private var transport: NoiseTransport?
    /// Set once the phone was unpaired while this link existed; nothing passes after that.
    public private(set) var isRevoked = false

    public init(identity: DeviceIdentity, peerPublicKey: Data,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        peer = DeviceIdentity.peerID(for: peerPublicKey)
        self.peerPublicKey = peerPublicKey
        handshake = try NoiseKKHandshake(role: .initiator, localStatic: identity.privateKey,
                                         remoteStatic: peerPublicKey, prologue: topspotPrologue, ephemeral: ephemeral)
    }

    public var isEstablished: Bool { transport != nil }
    public var sessionHash: Data? { transport?.handshakeHash }

    /// Tells a live link the current paired keys (docs/SECURITY.md gap 7). If its phone is no
    /// longer among them, the link ends at once, established or not: the session keys are
    /// dropped, and `start`, `receive` and `seal` throw `.revoked` from then on.
    public mutating func replaceAllowedKeys(_ keys: [Data]) -> SessionRevocation {
        if isRevoked { return .ended(peer) }
        guard !keys.contains(peerPublicKey) else { return .unaffected }
        isRevoked = true
        transport = nil
        return .ended(peer)
    }

    /// First bytes to write on the control characteristic.
    public mutating func start() throws -> Data {
        guard !isRevoked else { throw SecureControlError.revoked }
        return Data([SecureEnvelope.handshakeFirst.rawValue]) + (try handshake.writeFirst())
    }

    /// Feeds one complete control message. Returns decrypted control bytes once the
    /// session is established, or nil for the handshake reply.
    public mutating func receive(_ bytes: Data) throws -> Data? {
        guard !isRevoked else { throw SecureControlError.revoked }
        guard let kindByte = bytes.first, let kind = SecureEnvelope(rawValue: kindByte) else {
            throw SecureControlError.unexpectedMessage
        }
        let body = bytes.dropFirst() // A view; the handshake and open read slices in place.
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
        guard !isRevoked else { throw SecureControlError.revoked }
        guard transport != nil else { throw SecureControlError.notEstablished }
        return try transport!.sealedEnvelope(controlBytes)
    }
}

/// The iPhone's encrypted control channel for whichever paired client connects. KK needs
/// the initiator's key before reading message 1; rather than send an identifier that
/// would let others track the Mac, the gateway tries each paired key in turn.
public struct SecureControlResponder {
    private let identity: DeviceIdentity
    private var pairedKeys: [Data]
    private var transport: NoiseTransport?
    private var peerKey: Data?
    public private(set) var peer: PeerID?
    /// Set once the connected Mac was unpaired during the session; nothing passes after that.
    public private(set) var isRevoked = false

    /// Small-order keys are dropped here; `NoiseKKHandshake` would refuse them anyway.
    public init(identity: DeviceIdentity, pairedPublicKeys: [Data]) {
        self.identity = identity
        pairedKeys = pairedPublicKeys.filter { X25519KeyCheck.isAcceptable(publicKey: $0) }
    }

    public var isEstablished: Bool { transport != nil }
    public var sessionHash: Data? { transport?.handshakeHash }

    /// Replaces the paired keys this link accepts (docs/SECURITY.md gap 7). Before a session
    /// exists this only changes who may complete the handshake. If the established session's
    /// Mac is no longer among `keys`, the session ends at once: its keys are dropped, `peer`
    /// stays set so the app knows whom it was, and `receive` and `seal` throw `.revoked`.
    public mutating func replaceAllowedKeys(_ keys: [Data]) -> SessionRevocation {
        pairedKeys = keys.filter { X25519KeyCheck.isAcceptable(publicKey: $0) }
        if isRevoked, let peer { return .ended(peer) }
        guard let peerKey, let peer, !pairedKeys.contains(peerKey) else { return .unaffected }
        isRevoked = true
        transport = nil
        return .ended(peer)
    }

    /// Feeds one complete control message. Returns `.reply` for the handshake answer,
    /// `.control` for decrypted control bytes.
    public enum Output: Equatable {
        case reply(Data)
        case control(Data)
    }

    public mutating func receive(_ bytes: Data) throws -> Output {
        guard !isRevoked else { throw SecureControlError.revoked }
        guard let kindByte = bytes.first, let kind = SecureEnvelope(rawValue: kindByte) else {
            throw SecureControlError.unexpectedMessage
        }
        let body = bytes.dropFirst() // A view; the handshake and open read slices in place.
        switch (kind, transport) {
        case (.handshakeFirst, nil):
            for key in pairedKeys {
                guard var attempt = try? NoiseKKHandshake(role: .responder, localStatic: identity.privateKey,
                                                         remoteStatic: key, prologue: topspotPrologue),
                      (try? attempt.readFirst(body)) != nil else { continue }
                let (reply, established) = try attempt.writeSecond()
                transport = established
                peerKey = key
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
        guard !isRevoked else { throw SecureControlError.revoked }
        guard transport != nil else { throw SecureControlError.notEstablished }
        return try transport!.sealedEnvelope(controlBytes)
    }
}
