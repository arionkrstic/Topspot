import TopspotCore
import TopspotSecurity

/// A Mac with existing pairings must keep its original identity. A failed read is not an
/// empty store. Open the radio, USB monitor and session driver only after this gate returns.
struct MacStartupIdentity {
    enum Failure: Error { case missingIdentityWithPairedPhones }

    let identity: DeviceIdentity
    let peers: Set<PeerID>

    static func load(from store: DeviceStore) throws -> Self {
        let peers = try store.pairedPeers()
        if let existing = try store.loadIdentity() {
            return Self(identity: existing, peers: peers)
        }
        guard peers.isEmpty else { throw Failure.missingIdentityWithPairedPhones }
        // The normal first-run path returns only after the new identity has been saved.
        return Self(identity: try store.identity(), peers: peers)
    }
}
