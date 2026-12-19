import Crypto
import Foundation
import TopspotCore

/// Where a device keeps its own identity and the public keys of devices it paired with.
/// Production uses the Keychain (`KeychainDeviceStore`); tests use `InMemoryDeviceStore`.
public protocol DeviceStore: AnyObject {
    func loadIdentity() throws -> DeviceIdentity?
    func saveIdentity(_ identity: DeviceIdentity) throws
    func pairedKeys() throws -> [Data]
    func addPaired(publicKey: Data) throws
    /// Removes the pairing. Callers also end any live session with that device.
    func revoke(_ peer: PeerID) throws
}

public extension DeviceStore {
    /// The device's identity, created and saved on first use.
    func identity() throws -> DeviceIdentity {
        if let existing = try loadIdentity() { return existing }
        let fresh = DeviceIdentity()
        try saveIdentity(fresh)
        return fresh
    }

    func pairedPeers() throws -> Set<PeerID> {
        Set(try pairedKeys().map(DeviceIdentity.peerID(for:)))
    }

    func publicKey(for peer: PeerID) throws -> Data? {
        try pairedKeys().first { DeviceIdentity.peerID(for: $0) == peer }
    }
}

public final class InMemoryDeviceStore: DeviceStore {
    private var identityKey: Data?
    private var paired: [Data] = []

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
        guard !paired.contains(publicKey) else { return }
        paired.append(publicKey)
    }

    public func revoke(_ peer: PeerID) throws {
        paired.removeAll { DeviceIdentity.peerID(for: $0) == peer }
    }
}
