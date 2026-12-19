#if canImport(Security) && (os(macOS) || os(iOS))
import Crypto
import Foundation
import Security
import TopspotCore

/// Keychain-backed `DeviceStore`. Items are generic passwords in the data protection
/// keychain, readable after first unlock, never synchronized and never migrated to
/// another device, so a restored backup cannot impersonate this device.
///
/// Status: written against the public Security API; not yet compiled on an Apple SDK.
public final class KeychainDeviceStore: DeviceStore {
    private let service: String
    private let accessGroup: String?
    private static let identityAccount = "identity"
    private static let pairedPrefix = "paired."
    /// Not secret, but kept in the Keychain beside the keys it protects, so deleting the app's
    /// files does not reset it. Not yet checked: whether it survives reinstalling the app, and
    /// whether restoring a backup to the same device rolls it back.
    private static let ledgerAccount = "pairing-ledger"

    /// - Parameters:
    ///   - service: for example the app's bundle identifier plus `.topspot`.
    ///   - accessGroup: only if an extension must share these items.
    public init(service: String, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func loadIdentity() throws -> DeviceIdentity? {
        guard let raw = try read(account: Self.identityAccount) else { return nil }
        return DeviceIdentity(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw))
    }

    public func saveIdentity(_ identity: DeviceIdentity) throws {
        try write(identity.privateKey.rawRepresentation, account: Self.identityAccount)
    }

    public func pairedKeys() throws -> [Data] {
        var query = baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw KeychainError(status: status) }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  account.hasPrefix(Self.pairedPrefix),
                  let key = item[kSecValueData as String] as? Data,
                  X25519KeyCheck.isAcceptable(publicKey: key) else { return nil }
            return key
        }
    }

    public func addPaired(publicKey: Data) throws {
        guard X25519KeyCheck.isAcceptable(publicKey: publicKey) else { throw DeviceStoreError.invalidPublicKey }
        try write(publicKey, account: Self.pairedPrefix + DeviceIdentity.peerID(for: publicKey).raw)
    }

    public func loadPairingLedger() throws -> Data? {
        try read(account: Self.ledgerAccount)
    }

    public func savePairingLedger(_ encoded: Data) throws {
        try write(encoded, account: Self.ledgerAccount)
    }

    public func revoke(_ peer: PeerID) throws {
        var query = baseQuery()
        query[kSecAttrAccount as String] = Self.pairedPrefix + peer.raw
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func read(account: String) throws -> Data? {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return data
    }

    private func write(_ data: Data, account: String) throws {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

public struct KeychainError: Error, Equatable {
    public let status: OSStatus
}
#endif
