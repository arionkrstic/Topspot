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

    private enum Kind: UInt8 { case commit = 4, offer = 5, reveal = 6, confirm = 7, abort = 8 }

    /// Whether these bytes are a pairing message rather than a session message.
    public static func isPairing(_ bytes: Data) -> Bool {
        guard let first = bytes.first else { return false }
        return (Kind.commit.rawValue...Kind.abort.rawValue).contains(first)
    }

    public func encoded() -> Data {
        switch self {
        case .commit(let body): return Data([Kind.commit.rawValue]) + body
        case .offer(let body): return Data([Kind.offer.rawValue]) + body
        case .reveal(let body): return Data([Kind.reveal.rawValue]) + body
        case .confirm(let body): return Data([Kind.confirm.rawValue]) + body
        case .abort: return Data([Kind.abort.rawValue])
        }
    }

    public init(decoding bytes: Data) throws {
        guard let kind = bytes.first else { throw PairingError.invalidMessage }
        let body = Data(bytes.dropFirst())
        switch (kind, body.count) {
        case (Kind.commit.rawValue, 32): self = .commit(body)
        case (Kind.offer.rawValue, TopspotPairing.offerLength): self = .offer(body)
        case (Kind.reveal.rawValue, TopspotPairing.offerLength): self = .reveal(body)
        case (Kind.confirm.rawValue, 32): self = .confirm(body)
        case (Kind.abort.rawValue, 0): self = .abort
        default: throw PairingError.invalidMessage
        }
    }
}
