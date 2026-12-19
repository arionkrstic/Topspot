import Crypto
import Foundation

/// First-time pairing over BLE with a short authenticated string (SAS) that the user
/// confirms on both devices, using the hash-commitment ordering of ZRTP (RFC 6189,
/// section 4.4.1.1) and Bluetooth numeric comparison: the initiator commits to its keys
/// before seeing the responder's, so a man in the middle cannot search for a matching
/// code. Each attempt gives an attacker at most a one-in-a-million chance; Bluetooth's
/// own pairing is not relied on. The result is each side's long-term Curve25519 public
/// key, which later Noise KK handshakes authenticate.
public enum PairingError: Error, Equatable, Sendable {
    case wrongState
    case invalidMessage
    case commitmentMismatch
    case confirmationMismatch
}

public enum TopspotPairing {
    static let nonceLength = 16
    static let keyLength = 32
    static let commitLabel = Data("topspot-pair-commit-v1".utf8)
    static let keyLabel = Data("topspot-pair-v1".utf8)

    /// Message 2 and 3 layout: `[ephemeral:32][static:32][nonce:16]`.
    static let offerLength = keyLength * 2 + nonceLength

    static func commitment(_ offer: Data) -> Data {
        Data(SHA256.hash(data: commitLabel + offer))
    }

    public static func randomNonce() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<nonceLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

/// What both sides hold once the exchange completes, before the user confirms.
public struct PairingOutcome {
    /// Six digits to show on both screens. Pairing must not be stored unless the user
    /// confirms on both devices that the codes match.
    public let code: String
    public let remoteStatic: Data
    let confirmationKey: SymmetricKey
    let transcriptHash: Data
    let role: NoiseKKHandshake.Role

    init(sharedSecret: Data, transcript: Data, remoteStatic: Data, role: NoiseKKHandshake.Role) {
        let transcriptHash = Data(SHA256.hash(data: transcript))
        let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: sharedSecret),
                                              salt: transcriptHash, info: TopspotPairing.keyLabel, outputByteCount: 64)
        let bytes = material.withUnsafeBytes { Data($0) }
        let value = bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        code = String(format: "%06u", value % 1_000_000)
        confirmationKey = SymmetricKey(data: bytes.suffix(32))
        self.transcriptHash = transcriptHash
        self.remoteStatic = remoteStatic
        self.role = role
    }

    /// Sent only after the local user confirmed the code. Proves this side derived the same keys.
    public func confirmation() -> Data {
        Self.tag(key: confirmationKey, role: role, transcriptHash: transcriptHash)
    }

    /// Checks the peer's confirmation. Store `remoteStatic` only when this succeeds and
    /// the local user also confirmed.
    public func verifyPeerConfirmation(_ tag: Data) throws {
        let peerRole: NoiseKKHandshake.Role = role == .initiator ? .responder : .initiator
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Self.label(peerRole) + transcriptHash,
                                                     using: confirmationKey) else {
            throw PairingError.confirmationMismatch
        }
    }

    private static func label(_ role: NoiseKKHandshake.Role) -> Data {
        Data((role == .initiator ? "topspot-confirm-initiator" : "topspot-confirm-responder").utf8)
    }

    private static func tag(key: SymmetricKey, role: NoiseKKHandshake.Role, transcriptHash: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: label(role) + transcriptHash, using: key))
    }
}

/// The Mac's side: commit, read the phone's offer, reveal.
public struct PairingInitiator {
    private let localStatic: Curve25519.KeyAgreement.PrivateKey
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private let offer: Data
    private var commitment = Data()
    private var step = 0

    public init(localStatic: Curve25519.KeyAgreement.PrivateKey,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(),
                nonce: Data = TopspotPairing.randomNonce()) {
        precondition(nonce.count == TopspotPairing.nonceLength)
        self.localStatic = localStatic
        self.ephemeral = ephemeral
        offer = ephemeral.publicKey.rawRepresentation + localStatic.publicKey.rawRepresentation + nonce
    }

    /// Message 1: the commitment.
    public mutating func commit() throws -> Data {
        guard step == 0 else { throw PairingError.wrongState }
        commitment = TopspotPairing.commitment(offer)
        step = 1
        return commitment
    }

    /// Reads message 2 (the phone's offer) and returns message 3 (the reveal) plus the outcome.
    public mutating func reveal(after responderOffer: Data) throws -> (Data, PairingOutcome) {
        guard step == 1 else { throw PairingError.wrongState }
        let (remoteEphemeral, remoteStatic) = try PairingParsing.parse(responderOffer)
        guard let secret = X25519KeyCheck.sharedSecret(ephemeral, remoteEphemeral) else { throw PairingError.invalidMessage }
        step = 2
        let outcome = PairingOutcome(sharedSecret: secret, transcript: commitment + responderOffer + offer,
                                     remoteStatic: remoteStatic, role: .initiator)
        return (offer, outcome)
    }
}

/// The iPhone's side: read the commitment, offer, verify the reveal.
public struct PairingResponder {
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private let offer: Data
    private var commitment: Data?
    private var step = 0

    public init(localStatic: Curve25519.KeyAgreement.PrivateKey,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(),
                nonce: Data = TopspotPairing.randomNonce()) {
        precondition(nonce.count == TopspotPairing.nonceLength)
        self.ephemeral = ephemeral
        offer = ephemeral.publicKey.rawRepresentation + localStatic.publicKey.rawRepresentation + nonce
    }

    /// Reads message 1 and returns message 2.
    public mutating func respond(toCommitment commitment: Data) throws -> Data {
        guard step == 0 else { throw PairingError.wrongState }
        guard commitment.count == 32 else { throw PairingError.invalidMessage }
        self.commitment = commitment
        step = 1
        return offer
    }

    /// Reads message 3 and checks it against the commitment.
    public mutating func finish(reveal: Data) throws -> PairingOutcome {
        guard step == 1, let commitment else { throw PairingError.wrongState }
        guard TopspotPairing.commitment(reveal) == commitment else { throw PairingError.commitmentMismatch }
        let (remoteEphemeral, remoteStatic) = try PairingParsing.parse(reveal)
        guard let secret = X25519KeyCheck.sharedSecret(ephemeral, remoteEphemeral) else { throw PairingError.invalidMessage }
        step = 2
        return PairingOutcome(sharedSecret: secret, transcript: commitment + offer + reveal,
                              remoteStatic: remoteStatic, role: .responder)
    }
}

enum PairingParsing {
    /// Refuses small-order ephemeral and static keys (docs/SECURITY.md gap 6): a small-order
    /// static key would otherwise be stored as a paired device.
    static func parse(_ offer: Data) throws -> (Curve25519.KeyAgreement.PublicKey, Data) {
        guard offer.count == TopspotPairing.offerLength else { throw PairingError.invalidMessage }
        let bytes = [UInt8](offer)
        let k = TopspotPairing.keyLength
        guard let ephemeral = X25519KeyCheck.publicKey(Data(bytes[0..<k])),
              let staticKey = X25519KeyCheck.publicKey(Data(bytes[k..<(2 * k)])) else {
            throw PairingError.invalidMessage
        }
        return (ephemeral, staticKey.rawRepresentation)
    }
}
