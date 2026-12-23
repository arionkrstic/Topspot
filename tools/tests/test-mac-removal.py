#!/usr/bin/env python3
"""Run Mac removal/Connect handlers with recording adapters. No Keychain or connections.
Requires Python 3 and swiftc; checks ordering and failure state, not Apple radio behavior.
"""
import subprocess
import tempfile
from pathlib import Path

src = (Path(__file__).resolve().parents[2] / "Topspot/macOS/ClientController.swift").read_text()
def method(name):
    start = src.index(f"    func {name}(")
    return src[start:src.index("\n    }", start) + len("\n    }")]
available = next(line for line in src.splitlines() if line.strip().startswith("var availablePhones:"))
revoke, connect = method("revoke"), method("connect")

fixture = r"""
import Foundation
typealias PeerID = String
// Record preferences in memory; never consult or alter a user's defaults.
final class UserDefaults {
    static let standard = UserDefaults()
    private(set) var removed: [String] = []
    func removeObject(forKey key: String) { removed.append(key) }
}
final class TestStore {
    struct ReadOnly: Error {}
    var keys = Set(["A", "B", "C"])
    var fail = true
    var onDelete: ((PeerID) -> Void)?
    func revoke(_ phone: PeerID) throws {
        onDelete?(phone)
        if fail { throw ReadOnly() }
        keys.remove(phone)
    }
}
enum Event { case peerRevoked(PeerID), userConnect(PeerID) }
enum Trace { case lifecycle(String) }
struct Machine { var target: PeerID? }
final class Driver {
    var machine = Machine(), revoked: [PeerID] = [], dialled: [PeerID] = []
    func post(_ event: Event) {
        switch event {
        case .userConnect(let p): dialled.append(p)
        case .peerRevoked(let p): revoked.append(p)
        }
    }
}
struct Link {
    var peer: PeerID
    mutating func replaceAllowedKeys(_ keys: [Data]) {}
}
final class RoutingRecorder {
    var removing = false
    private(set) var requests = 0
    func connect() { requests += 1 }
}
final class Client {
    let routing = RoutingRecorder()
    private(set) var readinessUpdates = 0
    func updateRoutingReadiness() { readinessUpdates += 1 }
    static func aliasKey(_ phone: PeerID) -> String { "alias/" + phone }
    var phoneAliases = ["A": "First", "B": "Second", "C": "Third"]
    var pairedPhones = ["A", "B", "C"], pendingRemovals: Set<PeerID> = []
    var lastAuthenticated: [PeerID: Int] = [:], confirmingPhone: PeerID?, secure: Link?
    var sessionPhone: PeerID?, selectedPhone: PeerID?, knownGateway: Int?, pairingMode=false
    let store = TestStore(), driver = Driver()
    var localSessionsEnded = 0, controlClosed = 0, cancelledPairings = 0, logs: [String] = []
    func cancelPairing() { if pairingMode { cancelledPairings += 1; pairingMode = false; confirmingPhone = nil } }
    func disconnect() { localSessionsEnded += 1; driver.machine.target = nil }
    func disconnectControl() { controlClosed += 1; secure = nil }
    func record(_ event: Trace) { if case .lifecycle(let name) = event { logs.append(name) } }
    func retireMux() {}
    func clearDiscoveryMemory() {}
    func startSampling() {}
"""
checks = r"""
}
@main struct Checks {
    static func main() {
        let c = Client()
        c.selectedPhone = "A"; c.sessionPhone = "A"; c.driver.machine.target = "A"; c.secure = Link(peer:"A")
        c.store.onDelete = { peer in
            precondition(peer == "A" && c.pendingRemovals.contains(peer))
            precondition(c.localSessionsEnded == 1 && c.controlClosed == 1 && c.secure == nil)
            precondition(c.sessionPhone == nil && c.driver.revoked.last == peer)
        }
        c.revoke("A")
        precondition(c.pairedPhones.contains("A") && c.store.keys.contains("A") && !c.availablePhones.contains("A"))
        precondition(c.selectedPhone == "B" && c.logs.isEmpty)
        c.selectedPhone = "A"; c.connect(); precondition(c.driver.dialled.isEmpty && c.routing.requests == 0 && c.readinessUpdates == 0)
        c.selectedPhone = "B"; c.connect(); precondition(c.driver.dialled == ["B"] && c.routing.requests == 1 && c.readinessUpdates == 1)
        c.driver.machine.target = "B"; c.secure = Link(peer:"B")
        // Removing another phone must not disrupt the working one, even with a locked store.
        c.store.onDelete = nil; c.revoke("C")
        precondition(c.localSessionsEnded == 1 && c.secure?.peer == "B" && c.sessionPhone == "B")
        precondition(c.pendingRemovals == ["A", "C"])
        precondition(c.phoneAliases == ["A":"First", "B":"Second", "C":"Third"] && UserDefaults.standard.removed.isEmpty)
        // Only the next explicit Retry removes the saved key; it can't affect B or C's retry.
        c.store.fail = false; c.revoke("A")
        precondition(c.localSessionsEnded == 1 && c.pendingRemovals == ["C"])
        precondition(c.store.keys == ["B", "C"] && c.pairedPhones == ["B", "C"] && c.availablePhones == ["B"])
        precondition(c.logs.last == "pairingRevoked")
        precondition(c.phoneAliases == ["B":"Second", "C":"Third"] && UserDefaults.standard.removed == ["alias/A"])
        let p = Client(); p.pairingMode = true; p.confirmingPhone = "A"; p.revoke("A")
        precondition(p.cancelledPairings == 1 && !p.pairingMode)
        let other = Client(); other.pairingMode = true; other.confirmingPhone = "B"; other.sessionPhone = "A"
        other.revoke("A"); precondition(other.pairingMode && other.cancelledPairings == 0 && other.controlClosed == 0)
        print("PASS: removal tears down before storage; denied retries cannot reconnect; unrelated active/pairing phones survive; explicit retry completes deletion.")
    }
}
"""
with tempfile.TemporaryDirectory(prefix="topspot-removal-") as folder:
    temp = Path(folder)
    swift = temp / "Checks.swift"
    swift.write_text("\n".join([fixture, available, connect, revoke, checks]))
    program = temp / "checks"
    subprocess.run(["swiftc", "-module-cache-path", str(temp / "modules"), "-parse-as-library",
                    str(swift), "-o", str(program)], check=True, timeout=120)
    subprocess.run([str(program)], check=True, timeout=10)
