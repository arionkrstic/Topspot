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
