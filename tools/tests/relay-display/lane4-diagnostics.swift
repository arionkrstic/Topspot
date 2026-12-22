import Foundation

// Exercises the extracted shipping controller transitions; UIKit grants, byte
// counters and peer/link events are inert. No radios, interfaces or display.
enum Lane4Diagnostics {
    @MainActor static func run() {
        var failures: [String] = []
        func check(_ ok: Bool, _ why: String) { if !ok { failures.append(why) } }
        let app = UIApplication.shared, c = Controller(), bytes = c.socks.counter
        app.deny = false
        app.applicationState = .background
        c.enteredBackground()
        bytes.value.rx += 1; c.read()
        app.applicationState = .active; c.returnedToForeground()
        check(c.lastBackgroundTraffic?.progress == 1, "served departure missing")
        app.applicationState = .background; c.enteredBackground()
        check(c.lastBackgroundTraffic == nil, "new served departure still showed previous trial")
        app.applicationState = .active; c.returnedToForeground()
        check(c.lastBackgroundTraffic?.readings == 0, "zero-callback run indistinguishable from ineligible departure")
        app.applicationState = .background
        c.transition(peer: nil, path: nil)
        c.enteredBackground()
        check(c.lastBackgroundTraffic == nil, "unserved departure retained previous result")
        app.applicationState = .active; c.returnedToForeground()
        check(c.lastBackgroundTraffic == nil, "unserved return reported previous trial")

        c.transition(peer: 1, path: .peerWiFi)
        bytes.value.rx = 100; bytes.value.tx = 100; c.read()
        app.applicationState = .background
        bytes.value.rx = 99; bytes.value.tx = 101
        let issued = app.issued
        c.enteredBackground()
        check(app.issued == issued, "one-sided counter reset received a transfer grant")
        app.applicationState = .active; c.returnedToForeground()
        c.awaitingTrafficAfterReturn = true
        bytes.value.rx = 98; bytes.value.tx = 102; c.read()
        check(c.awaitingTrafficAfterReturn, "reset counted as fresh post-return progress")

        // Link loss while away, followed by rapid same-peer/same-kind reacquisition,
        // must not mix counters or leak an old grant/return warning to the new relay.
        app.applicationState = .background; bytes.value.rx += 10; c.enteredBackground()
        let oldID = c.liveConnectionID, lastGrant = app.issued, expiry = app.callbacks.last
        bytes.value.rx += 1; c.read()
        c.transition(peer: 1, path: .usb)
        check(c.liveConnectionID == oldID, "healthy make-before-break changed owner")
        c.transition(peer: 1, path: nil)
        check(c.liveConnectionID == nil && app.ended.last == lastGrant, "loss retained identity or grant")
        c.transition(peer: 1, path: .usb)
        check(c.liveConnectionID != nil && c.liveConnectionID != oldID, "same-kind rebind reused identity")
        bytes.value.tx += 2; c.read()
        app.applicationState = .active; c.returnedToForeground()
        check(c.lastBackgroundTraffic == nil && !c.awaitingTrafficAfterReturn, "replacement inherited background episode")
        let resumedID = c.liveConnectionID; c.transition(peer: 2, path: .usb)
        check(c.liveConnectionID != resumedID, "different peer inherited identity")
        c.transition(peer: 2, path: .bluetooth, established: false)
        check(c.liveConnectionID == nil, "unbound BLE arm counted as a live path")
        c.transition(peer: 2, path: .bluetooth)
        check(c.liveConnectionID != nil, "established BLE path missing")
        bytes.value.tx += 1; app.applicationState = .background
        app.expireDuringBegin = true; c.enteredBackground(); app.expireDuringBegin = false
        let ended = app.ended
        check(ended.last == app.issued && app.issued > lastGrant, "synchronously expired grant leaked")
        expiry?(); app.callbacks.last?()
        check(app.ended == ended, "stale expiry ended another grant")
        app.applicationState = .active; c.returnedToForeground()
        check(app.ended == ended, "already ended token was released twice")

        // Exercise actual Stop/Start both after a published trial and while away.
        let beforeStopID = c.liveConnectionID
        check(c.lastBackgroundTraffic != nil, "return produced no trial before Stop")
        c.stop(); check(!c.running && c.lastBackgroundTraffic == nil && c.liveConnectionID == nil,
                        "stopped gateway retained prior result/connection")
        c.start(); c.transition(peer: 2, path: .bluetooth)
        check(c.running && c.lastBackgroundTraffic == nil && c.liveConnectionID != beforeStopID,
              "restart inherited the old connection/trial")
        app.applicationState = .background; bytes.value.tx += 3; c.enteredBackground(); c.read()
        c.stop(); c.start(); c.transition(peer: 2, path: .bluetooth)
        app.applicationState = .active; c.returnedToForeground()
        check(c.lastBackgroundTraffic == nil && !c.awaitingTrafficAfterReturn, "restart published a retired background run")

        bytes.value.rx += 18; bytes.value.tx += 7
        let raw = c.trafficMovieTotals()
        check(raw.down == bytes.value.rx && raw.up == bytes.value.tx, "PiP saw cached rather than current counters")

        // Deterministic clock verifies a suspended timer cannot award today's
        // grant based on yesterday's rate, even with both counters still rising.
        let t = ContinuousClock.now
        var w = RelayProgressWindow()
        _ = w.record(at: t, rx: 10, tx: 10)
        check(w.record(at: t.advanced(by: .seconds(1)), rx: 11, tx: 10), "fresh sample ignored")
        check(w.moving(at: t.advanced(by: .seconds(2)), rx: 11, tx: 10), "recent valid sample ignored")
        check(!w.moving(at: t.advanced(by: .seconds(6)), rx: 11, tx: 10), "old cached rate granted")
        check(!w.moving(at: t.advanced(by: .seconds(7)), rx: 12, tx: 11), "suspension burst granted")
        check(!w.record(at: t.advanced(by: .seconds(7)), rx: 12, tx: 11), "long gap counted")
        check(w.record(at: t.advanced(by: .seconds(8)), rx: 13, tx: 11), "clean follow-on interval ignored")

        if !failures.isEmpty { for f in failures { print("FAIL: " + f) }; exit(1) }
        print("PASS background diagnostic lifecycle, counter and grant regressions")
    }
}
