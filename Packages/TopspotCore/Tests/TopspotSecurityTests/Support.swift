import Crypto
import Foundation
import TopspotCore
import TopspotSecurity

/// A fixed X25519 private key whose 32 raw bytes are all `byte`.
func repeatedKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

/// Jitter-free randomness: always the midpoint.
struct SteadyRandom: RandomSource {
    mutating func nextUnit() -> Double { 0.5 }
}

/// `[length:2][message]`, the stream framing of a data-link handshake message or record, and its inverse.
func framed(_ message: Data) -> Data { Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message }
func unframed(_ bytes: Data) -> Data { Data(bytes.dropFirst(2)) }

/// The Mac's (initiator's) and the iPhone's (responder's) ends of a stream data link.
func streamClient(_ mac: DeviceIdentity, to phone: DeviceIdentity, session: Data,
                  _ transport: TransportKind = .peerWiFi) throws -> SecureStreamSession {
    try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session, transport: transport)
}
func streamGateway(_ phone: DeviceIdentity, from mac: DeviceIdentity, session: Data,
                   armed: TransportKind = .peerWiFi) throws -> SecureStreamSession {
    try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: armed)
}
