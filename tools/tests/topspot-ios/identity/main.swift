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
