#!/usr/bin/env python3
"""Exercise the Mac controller's published pairing fields, not Bluetooth or SwiftUI."""
from pathlib import Path
import subprocess, tempfile

here = Path(__file__).resolve().parent
mac = here.parents[3] / 'Topspot/macOS'
source = (mac / 'ClientController.swift').read_text()

def method(signature):
    start = source.index('    ' + signature)
    return source[start: source.index('\n    }', start) + len('\n    }')]

# Only the confirmation boundary is substituted. The package tests cover the protocol; here
# the controller must reflect its state without changing what the protocol decided.
fixture = """
import Foundation
struct PairingConfirmation {
    enum State: Equatable { case awaitingUser(code: String), awaitingPeer, paired, failed }
    enum Action { case sendConfirmation, abort, store }
    var state: State = .awaitingUser(code: "001023")
    mutating func userAnswered(codesMatch: Bool, now: Double) -> [Action] {
        guard case .awaitingUser = state else { return [] }
        state = codesMatch ? .awaitingPeer : .failed
        return codesMatch ? [.sendConfirmation] : [.abort]
    }
}
final class Client {
    var pairing: (initiator: Int, confirmation: PairingConfirmation?)? = (1, PairingConfirmation())
    var pairingCode: String? = "001023", pairingMessage: String? = "Compare"
    var pairingMode = true, now = 0.0, sends = 0, aborts = 0, stores = 0
    func peerAgreed() {
        confirm { state in
            guard case .awaitingPeer = state.state else { return [] }
            state.state = .paired
            return [.store]
        }
    }
    func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .store: stores += 1; endPairing("Paired.")
            case .sendConfirmation: sends += 1
            case .abort: sendPairing(.abort); endPairing("Pairing failed.")
            }
        }
    }
    func sendPairing(_ action: PairingConfirmation.Action) { if case .abort = action { aborts += 1 } }
    func endPairing(_ message: String?) {
        pairing = nil; pairingCode = nil; pairingMessage = message; pairingMode = false
    }
"""
fixture += '\n'.join(method(marker) for marker in
                    ('private func confirm(', 'func answerPairingCode(', 'func cancelPairing('))
fixture += """
}
@main struct Check {
    static func expect(_ ok: Bool, _ name: String) {
        if !ok { FileHandle.standardError.write(Data(("FAIL: " + name + "\\n").utf8)); exit(1) }
    }
    static func main() {
        let c = Client()
        c.answerPairingCode(matches: true)
        expect(c.sends == 1 && c.aborts == 0 && c.pairingMode, "wait for the iPhone, do not finish")
        expect(c.pairingCode == nil, "already-confirmed pairing still presents dead answer buttons")
        expect(c.pairingMessage?.contains("iPhone") == true, "name the device that still needs confirmation")
        expect(c.pairingMessage?.contains("0 0 1 0 2 3") == true, "retain every displayed digit including leading zeros")
        let waiting = c.pairingMessage
        c.answerPairingCode(matches: true)
        expect(c.sends == 1 && c.pairingMode && c.pairingMessage == waiting, "do not submit twice or erase the waiting message")
        c.cancelPairing()
        expect(c.aborts == 1 && !c.pairingMode && c.pairingMessage == nil, "Cancel ends the waiting attempt")
        c.peerAgreed()
        expect(c.stores == 0 && c.pairingMessage == nil, "late response cannot resurrect a cancelled panel")
        let live = Client()
        live.answerPairingCode(matches: true); live.peerAgreed()
        expect(live.sends == 1 && live.stores == 1 && !live.pairingMode && live.pairingMessage == "Paired.", "normal peer confirmation finishes")
        let mismatch = Client()
        mismatch.answerPairingCode(matches: false)
        expect(mismatch.sends == 0 && mismatch.aborts == 1 && !mismatch.pairingMode, "mismatch does not advance")
        print("Mac pairing panel: 9 controller assertions passed; no radio or rendering.")
    }
}
"""
with tempfile.TemporaryDirectory() as d:
    swift = Path(d) / 'main.swift'
    swift.write_text(fixture)
    exe = Path(d) / 'panel'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', '-module-cache-path', str(Path(d) / 'cache'), str(swift), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
