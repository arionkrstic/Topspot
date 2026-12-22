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
          model("Serving", 1, "someone’s private device name"),model("Stopped")] {
    precondition(m.phase == .unknown && !m.canRefresh && m.rate == nil && m.clients == nil && m.total == nil)
}
let paused = model("Paused")
precondition(paused.phase == .paused && paused.symbol == "pause.fill" && !paused.canRefresh)
precondition(paused.spokenStatus == "Topspot: Paused" && paused.total == nil)
for m in [paused, model("Waiting"), model("Offline"), model("Reconnecting"),
          model("Serving", stale: true), model("Serving", 0), model("Stopped")] {
    precondition(m.energy == 0 && m.rate == nil && m.path == nil)
}
precondition(model("Waiting", 0).clients == "0 Macs")
precondition(model("Serving", 1, "USB", 0).rate == "0 B/s")
for q: Int64? in [nil, -1, .max] { precondition(model("Serving", 1, "USB", q).rate == nil) }
precondition(model("Serving", 1, "USB", 15, -1).total == nil)
precondition(Readout.amount(.max) == "9.2 EB")
for r: Int64? in [nil, -1, 0, .max] {
    let m = model("Serving", 1, "USB", r)
    precondition(m.phase == .relay && m.energy == 0)
}
var last = 0.0
for r: Int64 in [1, 800, 30_000, 1_200_000, 12_000_000, 999_999_999_999_999_999] {
    let energy = model("Serving", 1, "USB", r).energy
    precondition(energy > last && energy <= 1)
    last = energy
}
func split(_ sum: Int64?, _ down: Int64?, _ up: Int64?, stale: Bool = false) -> Readout {
    .init(stale: stale, health: "Serving", clients: 1, transport: "USB",
          rateBytesPerSecond: sum, sessionBytes: 0, down: down, up: up)
}
for m in [split(nil, 1, 2), split(3, 1, nil), split(3, -1, 4), split(0, 1, 1),
          split(3, .max, .max), split(3, 1, 2, stale: true)] {
    precondition(m.down == nil && m.up == nil)
}
// The publisher truncates the two directions and the sum independently.
precondition(split(4, 1, 2).down == "1 B/s" && split(4, 1, 2).up == "2 B/s")
print("Link intensity, pause suppression and paired sample validation passed.")
print("Widget freshness, paths, rates, recovery, unsupported states and boundaries passed.")
let spoken = model("Serving").spokenStatus
precondition(spoken.contains("Relay ready") && spoken.contains("USB") && spoken.contains("1 Mac") && spoken.contains("1.8 kB/s"))
let silence = model("Serving", stale: true).spokenStatus
precondition(silence == "Topspot: Status out of date" && !silence.contains("USB") && !silence.contains("/s"))
precondition(model("Serving", 1, "private-SSID").spokenStatus == "Topspot: Status unavailable")
print("Compact and minimal spoken labels disclose no stale rate or supplied identity.")
