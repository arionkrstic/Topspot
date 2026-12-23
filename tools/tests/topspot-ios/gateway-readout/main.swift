// Compile alongside GatewayReadout.swift, linking the actual TopspotCore module.
import Foundation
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
                            hasPairedMac: paired, awaitingTraffic: returned,
                            pairing: .idle, at: .distantPast) ?? ""
}
precondition(hint(.stopped).contains("Start Relay"))
precondition(hint(.stopped, paired: false).contains("Pair a Mac"))
precondition(hint(.waitingForClient).contains("Connect"))
precondition(hint(.waitingForClient, paired: false).contains("Pair a Mac"))
precondition(hint(.waitingForClient, cell: false, paired: false).contains("Pair a Mac"),
             "An unpaired Mac can pair locally before the phone has cellular data.")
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
precondition(hint(.stopped, .unknown).contains("Checking Bluetooth"))
print("22 phone guidance checks passed across relay state, pairing, permissions, and recovery.")

// UI-only projections; a matching answer on the phone must never claim completion.
let deadline = Date(timeIntervalSince1970: 1_700_000_100)
let window = GatewayPairingPhase.discoverable(until: deadline)
precondition(GatewayPairingPhase.idle.prompt(bluetooth: .poweredOn, at: deadline) == .invite(expired: false))
precondition(window.prompt(bluetooth: .poweredOn, at: deadline.addingTimeInterval(-0.001)) ==
             .progress("Open Topspot on your Mac. If no iPhone is paired, choose “Pair an iPhone…”. " +
                       "Otherwise, open Advanced and choose “Pair another iPhone…”."),
             "An unexpired invite must explain how to pair on both a new and a previously paired Mac.")
precondition(window.prompt(bluetooth: .poweredOn, at: deadline) == .invite(expired: true))
precondition(window.prompt(bluetooth: .poweredOn, at: deadline.addingTimeInterval(60)) == .invite(expired: true))
let exchange = GatewayPairingPhase.exchanging
precondition(exchange.prompt(bluetooth: .poweredOn, at: deadline) ==
             .progress("Keep Topspot open on both devices. A code will appear on each screen."))
let answer = GatewayPairingPhase.compare("001234")
let waiting = GatewayPairingPhase.waitingForMac(code: "001234")
precondition(answer.prompt(bluetooth: .poweredOn, at: deadline) == .digits("001234", alreadyConfirmed: false))
precondition(waiting.prompt(bluetooth: .poweredOn, at: deadline) == .digits("001234", alreadyConfirmed: true))
for phase in [GatewayPairingPhase.idle, window, exchange, answer, waiting] {
    for radio in [BluetoothAvailability.unauthorized, .poweredOff, .unsupported, .unknown] {
        guard case .unavailable(_, let offerSettings) = phase.prompt(bluetooth: radio, at: deadline) else {
            preconditionFailure("Radio is unavailable; do not offer to pair or approve a code.")
        }
        precondition(offerSettings == (radio == .unauthorized))
    }
}
print("27 pairing screen cases passed: both Mac entry points, invitation expiry, permissions, exchange, and read-only confirmed digits.")
