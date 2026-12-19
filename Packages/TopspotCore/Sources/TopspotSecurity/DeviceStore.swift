import Crypto
import Foundation
import TopspotCore

public enum DeviceStoreError: Error, Equatable, Sendable {
    /// Not a 32-byte X25519 key, or a small-order one (docs/SECURITY.md gap 6).
    case invalidPublicKey
}

/// Where a device keeps its own identity, the public keys of devices it paired with and,
/// on the gateway, the pairing ledger that keeps failed attempts and lockouts across
/// restarts. Production uses the Keychain (`KeychainDeviceStore`); tests use `InMemoryDeviceStore`.
public protocol DeviceStore: AnyObject {
    func loadIdentity() throws -> DeviceIdentity?
    func saveIdentity(_ identity: DeviceIdentity) throws
    func pairedKeys() throws -> [Data]
    /// Throws `DeviceStoreError.invalidPublicKey` for a malformed or small-order key.
    func addPaired(publicKey: Data) throws
    /// Removes the pairing. Callers also end any live session with that device
    /// (`SecureControlResponder.replaceAllowedKeys`, `SecureControlInitiator.replaceAllowedKeys`).
    func revoke(_ peer: PeerID) throws
    /// The encoded `PairingLedger`, or nil if none was ever saved.
    func loadPairingLedger() throws -> Data?
    func savePairingLedger(_ encoded: Data) throws
}

public extension DeviceStore {
    /// The device's identity, created and saved on first use. A device that creates its
    /// identity also saves an empty pairing ledger if it has none, so that from then on a
    /// missing ledger means it was lost or removed, which `pairingLedger(now:)` treats as a lockout.
    func identity() throws -> DeviceIdentity {
        if let existing = try loadIdentity() { return existing }
        let fresh = DeviceIdentity()
        try saveIdentity(fresh)
        do {
            if try loadPairingLedger() == nil { try savePairingLedger(PairingLedger().encoded()) }
        } catch {
            // Unreadable: leave it; `pairingLedger(now:)` fails safe.
        }
        return fresh
    }

    func pairedPeers() throws -> Set<PeerID> {
        Set(try pairedKeys().map(DeviceIdentity.peerID(for:)))
    }

    func publicKey(for peer: PeerID) throws -> Data? {
        try pairedKeys().first { DeviceIdentity.peerID(for: $0) == peer }
    }

    /// The saved pairing ledger, failing safe: a ledger that is missing, unreadable or does not
    /// decode yields `PairingLedger.failSafe`, a short lockout, never an open gateway.
    /// `now` is wall-clock time (`Date().timeIntervalSince1970`), the only clock that survives a restart.
    func pairingLedger(now: TimeInterval, policy: PairingLedger.Policy = PairingLedger.Policy()) -> PairingLedger {
        guard let data = try? loadPairingLedger() else { return .failSafe(now: now, policy: policy) }
        return PairingLedger.decode(data, now: now, policy: policy)
    }

    func save(_ ledger: PairingLedger) throws {
        try savePairingLedger(ledger.encoded())
    }
}

public final class InMemoryDeviceStore: DeviceStore {
    private var identityKey: Data?
    private var paired: [Data] = []
    private var ledger: Data?

    public init() {}

    public func loadIdentity() throws -> DeviceIdentity? {
        guard let identityKey else { return nil }
        return DeviceIdentity(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: identityKey))
    }

    public func saveIdentity(_ identity: DeviceIdentity) throws {
        identityKey = identity.privateKey.rawRepresentation
    }

    public func pairedKeys() throws -> [Data] { paired }

    public func addPaired(publicKey: Data) throws {
        guard X25519KeyCheck.isAcceptable(publicKey: publicKey) else { throw DeviceStoreError.invalidPublicKey }
        guard !paired.contains(publicKey) else { return }
        paired.append(publicKey)
    }

    public func revoke(_ peer: PeerID) throws {
        paired.removeAll { DeviceIdentity.peerID(for: $0) == peer }
    }

    public func loadPairingLedger() throws -> Data? { ledger }

    public func savePairingLedger(_ encoded: Data) throws { ledger = encoded }
}
