import TopspotCore

/// Removing a Mac rules it out of the current pairing window, including an
/// exchange whose peer has not revealed its identity yet.
struct GatewayPairingConsent {
    private var removed: Set<PeerID> = []
    private var confirmingPeer: PeerID?

    mutating func openNewWindow() {
        removed.removeAll()
    }

    mutating func bindRevealedPeer(_ peer: PeerID) -> Bool {
        guard confirmingPeer == nil, !removed.contains(peer) else { return false }
        confirmingPeer = peer
        return true
    }

    /// Returns true if the current, identified exchange needs to be cancelled.
    mutating func revoke(_ peer: PeerID) -> Bool {
        removed.insert(peer)
        return confirmingPeer == peer
    }

    func allowsCompletion(for peer: PeerID) -> Bool {
        confirmingPeer == peer && !removed.contains(peer)
    }

    mutating func finishAttempt() {
        confirmingPeer = nil
    }
}
