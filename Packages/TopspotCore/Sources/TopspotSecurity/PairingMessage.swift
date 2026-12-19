import Foundation

/// Pairing messages on the BLE control characteristic, before any Noise session exists.
/// They share the envelope byte space with `SecureEnvelope` (1-3) and use 4-8. Every
/// length is fixed, so malformed input is rejected before it reaches the pairing code.
public enum PairingMessage: Equatable, Sendable {
    case commit(Data)        // 32-byte commitment, Mac → iPhone
    case offer(Data)         // 80-byte keys and nonce, iPhone → Mac
    case reveal(Data)        // 80-byte keys and nonce, Mac → iPhone
    case confirm(Data)       // 32-byte HMAC confirmation, both ways, after the user confirms
    case abort               // either way; discard all pairing state

    private static let commitKind: UInt8 = 4
    private static let offerKind: UInt8 = 5
    private static let revealKind: UInt8 = 6
    private static let confirmKind: UInt8 = 7
    private static let abortKind: UInt8 = 8

    /// Whether these bytes are a pairing message rather than a session message.
    public static func isPairing(_ bytes: Data) -> Bool {
        guard let first = bytes.first else { return false }
        return (commitKind...abortKind).contains(first)
    }

    public func encoded() -> Data {
        switch self {
        case .commit(let body): return Data([Self.commitKind]) + body
        case .offer(let body): return Data([Self.offerKind]) + body
        case .reveal(let body): return Data([Self.revealKind]) + body
        case .confirm(let body): return Data([Self.confirmKind]) + body
        case .abort: return Data([Self.abortKind])
        }
    }

    public init(decoding bytes: Data) throws {
        guard let kind = bytes.first else { throw PairingError.invalidMessage }
        let body = Data(bytes.dropFirst())
        switch (kind, body.count) {
        case (Self.commitKind, 32): self = .commit(body)
        case (Self.offerKind, TopspotPairing.offerLength): self = .offer(body)
        case (Self.revealKind, TopspotPairing.offerLength): self = .reveal(body)
        case (Self.confirmKind, 32): self = .confirm(body)
        case (Self.abortKind, 0): self = .abort
        default: throw PairingError.invalidMessage
        }
    }
}
