import Foundation
import TopspotCore
import TopspotSecurity

/// An iPhone may start or pair only with an identity backed by its own storage.
/// Load existing records before any write: a temporarily inaccessible record is
/// not a first launch. A missing identity with surviving peers needs repair, not
/// a replacement identity that those peers do not recognize.
struct GatewayStoredCredentials {
    let identity: DeviceIdentity
    let peers: Set<PeerID>
    let ledger: PairingLedger

    private enum LoadError: Error { case missingIdentityForSavedPeers }

    static func load(from store: DeviceStore, now: TimeInterval) throws -> Self {
        let existing = try store.loadIdentity()
        let peers = try store.pairedPeers()
        guard existing != nil || peers.isEmpty else { throw LoadError.missingIdentityForSavedPeers }
        let encodedLedger = try store.loadPairingLedger()

        let identity: DeviceIdentity
        if let existing {
            identity = existing
        } else {
            // A fresh identity may be used only after the write succeeds.
            identity = DeviceIdentity()
            try store.saveIdentity(identity)
        }
        let ledger = encodedLedger.map { PairingLedger.decode($0, now: now) }
            ?? (existing == nil ? PairingLedger() : .failSafe(now: now))
        try store.save(ledger)
        return Self(identity: identity, peers: peers, ledger: ledger)
    }
}
