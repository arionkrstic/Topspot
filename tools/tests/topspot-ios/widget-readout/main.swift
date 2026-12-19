// swiftc Topspot/Widgets/GatewayActivityReadout.swift tools/tests/topspot-ios/widget-readout/main.swift -o /tmp/topspot-widget-test && /tmp/topspot-widget-test
// These are the widget's actual label/badge rules; rendering and stale-date delivery require ActivityKit.
for health in ["Serving", "Offline", "Waiting", "Reconnecting"] {
    let expired = GatewayActivityReadout(stale: true, health: health, clients: 1,
                                         transport: "USB", throughput: "Heavy")
    precondition(expired.status == "Status out of date" && expired.compact == "Stale")
    precondition(expired.symbol == "clock" && expired.metrics == nil)

    let current = GatewayActivityReadout(stale: false, health: health, clients: 1,
                                         transport: "USB", throughput: "Heavy")
    precondition(current.status == health && current.metrics?.clients == "1 Mac")
    precondition(current.metrics?.transport == "USB" && current.metrics?.throughput == "Heavy")
    precondition(current.compact == (health == "Serving" ? "Heavy" : health))
    precondition(current.symbol == (health == "Serving" ? "antenna.radiowaves.left.and.right" : "exclamationmark.triangle"))
}

let waiting = GatewayActivityReadout(stale: false, health: "Waiting", clients: 0,
                                     transport: "None", throughput: "Idle")
precondition(waiting.metrics?.clients == "0 Macs")
print("Fresh and expired widget readouts passed.")
