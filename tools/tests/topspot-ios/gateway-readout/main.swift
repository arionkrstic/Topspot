// Compile alongside GatewayReadout.swift, linking the actual TopspotCore module.
import TopspotCore

let mac = PeerID("fixture")
for transport in TransportKind.allCases {
    let link = GatewaySessionStatus.serving(mac, transport)
    let noCell = GatewayReadout(link, cellularAvailable: false)
    precondition(noCell.title == "Offline: no cellular data" && noCell.health == .offline)
    let restored = GatewayReadout(link, cellularAvailable: true)
    precondition(restored.title == "Relay ready · " + StatusPresentation.name(transport) && restored.health == .serving)
}

for status in [GatewaySessionStatus.waitingForClient, .authenticating, .clientConnected(mac)] {
    for available in [false, true] {
        let waiting = GatewayReadout(status, cellularAvailable: available)
        precondition(waiting.health == .waiting && !waiting.title.contains("Relay ready"))
    }
}

let recovering = GatewaySessionStatus.controlRecovering(mac)
precondition(GatewayReadout(recovering, cellularAvailable: false).health == .offline)
precondition(GatewayReadout(recovering, cellularAvailable: true).health == .reconnecting)
precondition(GatewayReadout(.stopped, cellularAvailable: true).health == .offline)
print("iPhone cellular and session readouts passed.")

// What the phone should tell the user to do next. A stale traffic warning
// must not mask a more immediate lack of cellular or Bluetooth permission.
func hint(_ state: GatewaySessionStatus, _ radio: BluetoothAvailability = .poweredOn,
          cell: Bool = true, paired: Bool = true, returned: Bool = false) -> String {
    GatewayReadout.nextStep(for: state, bluetooth: radio, cellular: cell,
                            hasPairedMac: paired, awaitingTraffic: returned)
}
precondition(hint(.stopped).contains("Start Relay"))
precondition(hint(.stopped, paired: false).contains("pair your first Mac"))
precondition(hint(.waitingForClient).contains("Connect"))
precondition(hint(.waitingForClient, paired: false).contains("pair your first Mac"))
precondition(hint(.waitingForClient, .unauthorized).contains("Settings"))
precondition(hint(.waitingForClient, .poweredOff).contains("Turn on Bluetooth"))
precondition(hint(.waitingForClient, .unsupported).contains("isn’t available"))
precondition(hint(.waitingForClient, .unknown).contains("Checking Bluetooth"))
precondition(hint(.authenticating).contains("Keep Topspot open"))
precondition(hint(.clientConnected(mac)).contains("data link"))
precondition(hint(.controlRecovering(mac)).contains("nearby"))
for path in TransportKind.allCases {
    let ready = GatewaySessionStatus.serving(mac, path)
    precondition(hint(ready).contains("Check Internet access on your Mac"))
    precondition(hint(ready, returned: true).contains("reconnect"))
    precondition(hint(ready, cell: false, returned: true).contains("cellular"))
}
print("20 phone guidance checks passed across relay state, pairing, permissions, and recovery.")
