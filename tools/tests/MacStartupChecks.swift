// Build beside Topspot/macOS/MacStartupIdentity.swift with products TopspotSecurity and
// TopspotCore. All keys, peers and failures are synthetic. No Keychain or radios are used.
import Foundation
import TopspotCore
import TopspotSecurity

private final class FaultStore: DeviceStore {
    enum Fault: Error { case peers, read, save }
    var failure: Fault?
    var existing: DeviceIdentity?
    var peerKeys: [Data] = []
    var saveAttempts = 0
    var ledgerWrites = 0
    func loadIdentity() throws -> DeviceIdentity? {
        if failure == .read { throw Fault.read }
        return existing
    }
    func saveIdentity(_ value: DeviceIdentity) throws {
        saveAttempts += 1
        if failure == .save { throw Fault.save }
        existing = value
    }
    func pairedKeys() throws -> [Data] {
        if failure == .peers { throw Fault.peers }
        return peerKeys
    }
    func addPaired(publicKey: Data) throws { fatalError("Startup must not change paired keys") }
    func revoke(_ peer: PeerID) throws { fatalError("Startup must not revoke a peer") }
    func loadPairingLedger() throws -> Data? { nil }
    func savePairingLedger(_ encoded: Data) throws { ledgerWrites += 1 }
}

@main struct MacStartupChecks {
    static func main() throws {
        // Existing identity and authorized inventory survive both independent read failures.
        let store = FaultStore()
        let saved = DeviceIdentity(), phone = DeviceIdentity()
        store.existing = saved
        store.peerKeys = [phone.publicKey]
        for fault in [FaultStore.Fault.peers, .read] {
            store.failure = fault
            do {
                _ = try MacStartupIdentity.load(from: store)
                fatalError("A failed read must not produce a runnable controller input")
            } catch let err as FaultStore.Fault {
                precondition(err == fault)
            }
            precondition(store.saveAttempts == 0 && store.ledgerWrites == 0)
            store.failure = nil
            let retry = try MacStartupIdentity.load(from: store)
            precondition(retry.identity.peerID == saved.peerID && retry.peers == [phone.peerID])
        }

        // Even if a different install lost this Mac's identity, don't orphan those pairings.
        store.existing = nil
        do {
            _ = try MacStartupIdentity.load(from: store)
            fatalError("Missing identity with saved phones must not regenerate")
        } catch MacStartupIdentity.Failure.missingIdentityWithPairedPhones {}
        precondition(store.saveAttempts == 0 && store.ledgerWrites == 0 && store.peerKeys == [phone.publicKey])

        // Only a verified empty store may take the established first-run path. Never report
        // success on a failed write, even after multiple explicit retries.
        store.peerKeys = []
        store.failure = .save
        for _ in 0..<2 {
            do {
                _ = try MacStartupIdentity.load(from: store)
                fatalError("Returning an unpersisted first-run identity is not allowed")
            } catch FaultStore.Fault.save {}
        }
        precondition(store.existing == nil && store.saveAttempts == 2 && store.ledgerWrites == 0)
        store.failure = nil
        let first = try MacStartupIdentity.load(from: store)
        let second = try MacStartupIdentity.load(from: store)
        precondition(first.peers.isEmpty && first.identity.peerID == store.existing?.peerID)
        precondition(second.identity.peerID == first.identity.peerID && store.saveAttempts == 3 && store.ledgerWrites == 1)
        print("PASS: stored identity and peers survived read failures and retry; orphaned pairings and failed saves remained blocked; first-run identity persisted once.")
    }
}
