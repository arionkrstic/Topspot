import Foundation
var capture = GatewayRateObservation<String>()
let session = UUID(), next = UUID()
func projection(_ now: TimeInterval, stale: Bool = false) -> GatewayActivityReadout {
    let p = capture.current(now: now)
    return .init(stale: stale, health: "Serving", clients: 1, transport: "USB",
                 rateBytesPerSecond: p?.sum, sessionBytes: 0, down: p?.down, up: p?.up)
}
capture.record(down: 0, up: 0, now: 1)
precondition(projection(1).rate == nil)
capture.setScope(session, "USB")
capture.record(down: 0, up: 0, now: 2)
precondition(projection(2).rate == nil) // not a measured interval on this scope
capture.record(down: 0, up: 0, now: 4)
precondition(projection(4).down == "0 B/s" && projection(4).up == "0 B/s")
capture.record(down: 1500, up: 500, now: 5)
precondition(projection(5).rate == "2 kB/s" && projection(5).down == "1.5 kB/s" && projection(5).up == "500 B/s")
precondition(capture.current(now: 8)?.displayRemaining == 62)
precondition(projection(5, stale: true).down == nil && projection(5, stale: true).rate == nil)
precondition(projection(13).rate == nil) // exact freshness cutoff; opening app must not re-date it
capture.record(down: 19, up: 22, now: 100)
precondition(projection(100).down == nil) // gap through suspension: first observation is baseline
capture.record(down: 19, up: 22, now: 101)
precondition(projection(101).rate == "41 B/s")
capture.setScope(session, "Bluetooth")
precondition(projection(101).rate == nil)
capture.record(down: 10, up: 20, now: 102); capture.record(down: 11, up: 22, now: 103)
capture.setScope(next, "Bluetooth"); precondition(projection(103).rate == nil)
capture.record(down: 10, up: 20, now: 104); capture.record(down: .infinity, up: 3, now: 105)
precondition(projection(105).down == nil)
capture.setScope(next, nil)
capture.record(down: 10, up: 20, now: 106); capture.record(down: 15, up: 25, now: 107)
precondition(projection(107).rate == nil)
print("Actual rate projection rejects absent/stale/gap/path-change/wrong-generation/invalid samples; genuine idle is zero.")
