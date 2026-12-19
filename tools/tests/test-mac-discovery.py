#!/usr/bin/env python3
"""Run the production Mac discovery handler against a recording adapter (Swift 5.9+).
No radio, network connection, physical host permission or package dependencies are needed.
This is a handler regression: it simulates a CoreBluetooth callback, not its timing on hardware.
"""
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
source = (root / "Topspot/macOS/ClientController.swift").read_text()
start = source.index("    private func discovered(")
end = source.index("    private func connectGateway(", start)
handler = source[start:end]

# Isolate the exact production branch. Keep only its collaborators synthetic: connection
# attempts are recorded, never made, and all identifiers belong to this process.
preamble = r"""import Foundation
struct Machine { var controlConnecting=false }
struct Driver { var machine=Machine() }
final class TestController {
    let now: TimeInterval = 100
    var gatewayDevice:UUID?
    var pairingMode=false
    var pairingRefusals: [UUID:TimeInterval]=[:]
    var deniedPeripherals:[UUID]=[]
    var sessionPhone:String?
    var lastAuthenticated:[String:UUID]=[:]
    var heldPeripheral:UUID?
    var driver=Driver()
    var discoveryGeneration:UInt64=0
    static let preferredPeripheralWait:Double=60
    var connections:[UUID]=[]
    private func connectGateway(_ device:UUID) { connections.append(device) }
    func deliver(_ device:UUID) { discovered(device) }
"""
checks = r"""}
@main struct Stub {
    static func main() {
        var mismatches = 0
        for pairing in [false,true] {
            for connecting in [false,true] {
                for cachedPeer in [false,true] {
                    let c=TestController(); let phone=UUID()
                    c.sessionPhone = cachedPeer ? "fixturePeer" : nil
                    if cachedPeer { c.lastAuthenticated["fixturePeer"]=phone }
                    c.pairingMode=pairing; c.driver.machine.controlConnecting=connecting
                    c.deliver(phone)
                    let expected = pairing || connecting
                    if (c.connections == [phone]) != expected {
                        print("FAIL: stopped app accepted queued didDiscover; pairing=\(pairing), connecting=\(connecting), cachedPeer=\(cachedPeer).")
                        mismatches+=1
                    }
                }
            }
        }
        let blocked=TestController(); let peer=UUID()
        blocked.driver.machine.controlConnecting=true; blocked.deniedPeripherals=[peer]; blocked.deliver(peer)
        if !blocked.connections.isEmpty { print("FAIL: deny regression."); mismatches+=1 }
        let refused=TestController()
        refused.pairingMode=true; refused.pairingRefusals[peer]=101; refused.deliver(peer)
        if !refused.connections.isEmpty { print("FAIL: pairing refusal regression."); mismatches+=1 }
        if mismatches>0 {exit(1)}; print("PASS: 8 idle/pair/connect discovery combinations and 2 refusal cases.")
    }
}
"""

with tempfile.TemporaryDirectory(prefix="topspot-discovery-") as folder:
    temp = Path(folder)
    src, exe = temp / "DiscoveryChecks.swift", temp / "discovery-checks"
    src.write_text(preamble + handler + checks)
    subprocess.run(["swiftc", "-module-cache-path", str(temp / "modules"), "-parse-as-library",
                    str(src), "-o", str(exe)], check=True, timeout=120)
    subprocess.run([str(exe)], check=True, timeout=10)
