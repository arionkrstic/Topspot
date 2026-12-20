// Compile with Topspot/Widgets/GatewayActivityReadout.swift. This tests the shipping rules,
// not system rendering. A stale or impossible snapshot must never appear live.
typealias Readout = GatewayActivityReadout
func model(_ h: String, _ n: Int = 1, _ path: String = "USB", _ r: Int64? = 1_800,
           _ bytes: Int64 = 30_100, stale: Bool = false) -> Readout {
    .init(stale: stale, health: h, clients: n, transport: path, rateBytesPerSecond: r, sessionBytes: bytes)
}
for h in ["Serving","Offline","Waiting","Reconnecting","Paused","Stopped","unknown"] {
    let m = model(h, stale: true)
    precondition(m.status == "Status out of date" && m.compact == "Stale" && m.symbol == "clock")
    precondition(!m.canRefresh && !m.hasMetrics && m.clients == nil && m.path == nil && m.rate == nil && m.total == nil)
}
for (path, label) in [("Bluetooth","Bluetooth"),("USB","USB"),("Peer-to-peer Wi-Fi","Peer Wi-Fi")] {
    let m = model("Serving", 1, path)
    precondition(m.status == "Relay ready" && m.compact == "1.8 kB/s" && m.canRefresh)
    precondition(m.clients == "1 Mac" && m.rate == "1.8 kB/s" && m.path == label && m.total == "30 kB")
}
for (h, q) in [("Waiting", Readout.Phase.waiting), ("Reconnecting", .recovering), ("Offline", .unavailable)] {
    let m = model(h)
    precondition(m.phase == q && m.rate == nil && m.path == nil && m.total == "30 kB" && m.clients == "1 Mac")
}
for m in [model("Serving", 0),model("Serving", -1),model("Serving", 1, "None"),
          model("Serving", 1, "someone’s private device name"),model("Paused"),model("Stopped")] {
    precondition(m.phase == .unknown && !m.canRefresh && m.rate == nil && m.clients == nil && m.total == nil)
}
precondition(model("Waiting", 0).clients == "0 Macs")
precondition(model("Serving", 1, "USB", 0).rate == "0 B/s")
for q: Int64? in [nil, -1, .max] { precondition(model("Serving", 1, "USB", q).rate == nil) }
precondition(model("Serving", 1, "USB", 15, -1).total == nil)
precondition(Readout.amount(.max) == "9.2 EB")
print("Widget freshness, paths, rates, recovery, unsupported states and boundaries passed.")
let spoken = model("Serving").spokenStatus
precondition(spoken.contains("Relay ready") && spoken.contains("USB") && spoken.contains("1 Mac") && spoken.contains("1.8 kB/s"))
let silence = model("Serving", stale: true).spokenStatus
precondition(silence == "Topspot: Status out of date" && !silence.contains("USB") && !silence.contains("/s"))
precondition(model("Serving", 1, "private-SSID").spokenStatus == "Topspot: Status unavailable")
print("Compact and minimal spoken labels disclose no stale rate or supplied identity.")
