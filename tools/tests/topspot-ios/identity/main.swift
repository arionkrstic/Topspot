import Foundation
import TopspotCore
import TopspotSecurity

/// Test only the boundary between the app's startup policy and storage, using
/// the real credential loader and pairing ledger. No system Keychain is used.
final class StoreFixture: DeviceStore {
    enum Failure: Error, Equatable { case identityRead, identityWrite, peersRead, ledgerRead, ledgerWrite }

    var failure: Failure?
    var identity: DeviceIdentity?
    var peers: [Data] = []
    var ledger: Data?
    var identityWriteAttempts = 0
    var ledgerWriteAttempts = 0

    func loadIdentity() throws -> DeviceIdentity? {
        if failure == .identityRead { throw Failure.identityRead }
        return identity
    }

    func saveIdentity(_ identity: DeviceIdentity) throws {
        identityWriteAttempts += 1
        if failure == .identityWrite { throw Failure.identityWrite }
        self.identity = identity
    }

    func pairedKeys() throws -> [Data] {
        if failure == .peersRead { throw Failure.peersRead }
        return peers
    }

    func loadPairingLedger() throws -> Data? {
        if failure == .ledgerRead { throw Failure.ledgerRead }
        return ledger
    }

    func savePairingLedger(_ encoded: Data) throws {
        ledgerWriteAttempts += 1
        if failure == .ledgerWrite { throw Failure.ledgerWrite }
        ledger = encoded
    }

    func addPaired(publicKey: Data) throws { fatalError("Startup must not change peers") }
    func revoke(_ peer: PeerID) throws { fatalError("Startup must not change peers") }
}

let now: TimeInterval = 1_700_000_000
let stored = StoreFixture()
let original = DeviceIdentity()
let paired = DeviceIdentity()
let failedLedger = PairingLedger.failSafe(now: now)
let originalLedger = failedLedger.encoded()
stored.identity = original
stored.peers = [paired.publicKey]
stored.ledger = originalLedger

for failure: StoreFixture.Failure in [.identityRead, .peersRead, .ledgerRead] {
    stored.failure = failure
    precondition((try? GatewayStoredCredentials.load(from: stored, now: now)) == nil)
    precondition(stored.identity?.publicKey == original.publicKey)
    precondition(stored.peers == [paired.publicKey])
    precondition(stored.ledger == originalLedger)
    precondition(stored.identityWriteAttempts == 0 && stored.ledgerWriteAttempts == 0)
}
stored.failure = nil
let recovered = try GatewayStoredCredentials.load(from: stored, now: now)
precondition(recovered.identity.publicKey == original.publicKey)
precondition(recovered.peers == [DeviceIdentity.peerID(for: paired.publicKey)])
precondition(recovered.ledger == failedLedger)
precondition(stored.identityWriteAttempts == 0)

let orphaned = StoreFixture()
orphaned.peers = [paired.publicKey]
orphaned.ledger = originalLedger
precondition((try? GatewayStoredCredentials.load(from: orphaned, now: now)) == nil)
precondition(orphaned.identity == nil)
precondition(orphaned.peers == [paired.publicKey])
precondition(orphaned.ledger == originalLedger)
precondition(orphaned.identityWriteAttempts == 0 && orphaned.ledgerWriteAttempts == 0)

let new = StoreFixture()
new.failure = .identityWrite
precondition((try? GatewayStoredCredentials.load(from: new, now: now)) == nil)
precondition(new.identity == nil && new.ledgerWriteAttempts == 0)
new.failure = nil
let first = try GatewayStoredCredentials.load(from: new, now: now)
let relaunched = try GatewayStoredCredentials.load(from: new, now: now)
precondition(first.identity.publicKey == new.identity?.publicKey)
precondition(first.identity.publicKey == relaunched.identity.publicKey)
precondition(new.identityWriteAttempts == 2) // one failed write, one successful provision
precondition(first.peers.isEmpty && !first.ledger.isLocked(now: now))

let ledgerFailure = StoreFixture()
ledgerFailure.failure = .ledgerWrite
precondition((try? GatewayStoredCredentials.load(from: ledgerFailure, now: now)) == nil)
let persistedID = ledgerFailure.identity?.publicKey
precondition(persistedID != nil && ledgerFailure.ledger == nil)
ledgerFailure.failure = nil
let recoveredLedger = try GatewayStoredCredentials.load(from: ledgerFailure, now: now)
precondition(recoveredLedger.identity.publicKey == persistedID && ledgerFailure.identityWriteAttempts == 1)
precondition(recoveredLedger.ledger.isLocked(now: now)) // Missing for a now-existing identity

let corrupt = StoreFixture()
corrupt.identity = original
corrupt.ledger = Data("not a ledger".utf8)
let recoveredCorruption = try GatewayStoredCredentials.load(from: corrupt, now: now)
precondition(recoveredCorruption.ledger.isLocked(now: now))
precondition(corrupt.ledger == recoveredCorruption.ledger.encoded() && corrupt.identityWriteAttempts == 0)
print("Gateway credential storage checks passed")

var mac = PairingInitiator(localStatic: paired.privateKey)
let commitment = try mac.commit()
let pairingStore = StoreFixture()
var window = PairingWindow()
precondition(window.open(now: now))
pairingStore.failure = .ledgerWrite
let blocked = GatewayPairingStart.prepare(commitment: commitment, identity: original, window: &window,
                                         now: now + 1, store: pairingStore)
guard case .storageUnavailable = blocked else { fatalError("An unpersisted attempt must not prepare an offer") }
precondition(!window.isOpen(now: now + 1) && pairingStore.ledger == nil)
pairingStore.failure = nil
let stillClosed = GatewayPairingStart.prepare(commitment: commitment, identity: original, window: &window,
                                              now: now + 2, store: pairingStore)
guard case .refused = stillClosed else { fatalError("Only a fresh user-opened window can retry") }
precondition(pairingStore.ledgerWriteAttempts == 1)

precondition(window.open(now: now + 3))
let ready = GatewayPairingStart.prepare(commitment: commitment, identity: original, window: &window,
                                       now: now + 4, store: pairingStore)
guard case .ready(var responder, let offer) = ready else { fatalError("A persisted attempt must prepare an offer") }
precondition(pairingStore.ledger == window.ledger.encoded())
precondition(pairingStore.ledgerWriteAttempts == 2)
let (reveal, macOutcome) = try mac.reveal(after: offer)
let phoneOutcome = try responder.finish(reveal: reveal)
precondition(macOutcome.code == phoneOutcome.code)
var phoneConfirmation = PairingConfirmation(outcome: phoneOutcome, now: now)
let held = phoneConfirmation.receivedPeerConfirmation(macOutcome.confirmation(), now: now + 1)
precondition(held.isEmpty, "A peer's confirmation alone must not authorize a pairing")
let actions = phoneConfirmation.userAnswered(codesMatch: true, now: now + 2)
precondition(actions == [.sendConfirmation(phoneOutcome.confirmation()), .store(remoteStatic: paired.publicKey)])
print("Gateway pairing offer persistence checks passed")

let sameMac = paired.peerID
let otherMac = PeerID("other-mac")
var consent = GatewayPairingConsent()

// Remove after reveal but before an async peer answer invalidates the exact
// store permission used by the controller. The old window cannot restore it.
consent.openNewWindow()
precondition(consent.bindRevealedPeer(sameMac))
precondition(consent.allowsCompletion(for: sameMac))
var delayedConfirmation = PairingConfirmation(outcome: phoneOutcome, now: now)
let beforeRemoval = delayedConfirmation.userAnswered(codesMatch: true, now: now + 1)
precondition(beforeRemoval == [.sendConfirmation(phoneOutcome.confirmation())])
precondition(consent.revoke(sameMac), "Cancel the known matching exchange")
let delayedActions = delayedConfirmation.receivedPeerConfirmation(macOutcome.confirmation(), now: now + 2)
precondition(delayedActions == [.store(remoteStatic: paired.publicKey)])
for case .store(let peerKey) in delayedActions {
    precondition(!consent.allowsCompletion(for: DeviceIdentity.peerID(for: peerKey)),
                 "Even a valid delayed confirmation must not restore a removed peer")
}
consent.finishAttempt()
precondition(!consent.allowsCompletion(for: sameMac))
precondition(!consent.bindRevealedPeer(sameMac), "A late reveal may not re-add the Mac")

// A revocation before reveal also catches the same Mac, but need not abort an
// exchange from a different peer merely because its identity was not yet known.
consent.openNewWindow()
precondition(!consent.revoke(sameMac), "Do not cancel an unidentified exchange")
precondition(!consent.bindRevealedPeer(sameMac))
precondition(consent.bindRevealedPeer(otherMac))
precondition(!consent.revoke(sameMac), "Do not cancel an unrelated identified exchange")
precondition(consent.allowsCompletion(for: otherMac))
precondition(!consent.allowsCompletion(for: sameMac))
consent.finishAttempt()
precondition(!consent.allowsCompletion(for: otherMac), "An ended exchange cannot complete")

// The user can intentionally Pair again; that opens a distinct window.
consent.openNewWindow()
precondition(consent.bindRevealedPeer(sameMac))
precondition(consent.allowsCompletion(for: sameMac))
print("Gateway pairing revocation consent checks passed")
