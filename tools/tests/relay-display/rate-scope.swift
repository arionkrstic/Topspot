import Foundation

// The fixture feeds inert counters and path/cellular callbacks into the actual
// controller and PiP update. No OS background grant, network or display is used.
enum RateScope {
    @MainActor static func run() {
        let c = Controller(), bytes = c.socks.counter, monitor = c.trafficMonitor!
        let renderer = monitor.surface.display.sampleBufferRenderer
        var failures: [String] = []
        func check(_ ok: Bool, _ message: String) { if !ok { failures.append(message) } }
        func advance(_ down: Int64, _ up: Int64) {
            bytes.value.rx += down; bytes.value.tx += up
        }
        func baseline(_ context: String) {
            let prior = c.activity.rateReadings
            advance(20, 15)
            c.read()
            check(c.observedRates() == nil && c.activity.rateReadings == prior,
                  "\(context) published a rate on its baseline")
            check(c.traffic.value.downloaded == bytes.value.rx && c.traffic.value.uploaded == bytes.value.tx,
                  "\(context) withheld cumulative totals")
        }
        func observedIdle(_ context: String) {
            c.read()
            check(c.observedRates()?.down == 0 && c.observedRates()?.up == 0,
                  "\(context) did not distinguish observed idle from no sample")
        }
        func positive(_ context: String) {
            advance(60, 33); c.read()
            check((c.observedRates()?.down ?? 0) > 0 && (c.observedRates()?.up ?? 0) > 0,
                  "\(context) did not publish actual traffic")
        }

        baseline("Initial bound data path")
        positive("Steady path")
        precondition(monitor.movie.begin(serving: true, foreground: true, mix: true))
        check(monitor.movie.requestPocket(running: true), "could not stage an existing PiP expansion request")
        monitor.read(); advance(17, 1); monitor.read()
        check(renderer.last?.samples == 1, "PiP did not get a real initial observation")
        let departed = c.liveConnectionID
        let flushes = renderer.flushes
        c.setControl(up: false)
        check(c.liveConnectionID == departed, "control-only grace retired a flowing data path")
        positive("Control-only grace")
        c.setControl(up: true)
        check(renderer.flushes == flushes && (c.observedRates()?.down ?? 0) > 0,
              "control recovery discarded a continuous rate from the same path")
        c.setCellular(available: true)
        check(renderer.flushes == flushes, "unchanged cellular callback reset measurement")

        let priorTotal = c.traffic.value.downloaded
        c.setCellular(available: false)
        check(c.observedRates() == nil && c.traffic.value.downloaded == priorTotal, "cellular loss kept a cached rate or erased totals")
        check(renderer.last == nil && renderer.flushes == flushes + 1, "cellular loss left a stale queued PiP frame")
        baseline("No cellular")
        monitor.read(); advance(900, 600); monitor.read()
        check(renderer.last?.cellular == false && renderer.last?.samples == 0, "PiP measured rates while cellular was unavailable")
        c.setCellular(available: true)
        check(c.observedRates() == nil && renderer.last == nil, "cellular recovery replayed an offline or old rate")
        baseline("Cellular recovery")
        monitor.read()
        check(renderer.last?.cellular == true && renderer.last?.samples == 0, "PiP first recovery reading was not a baseline")
        observedIdle("Cellular recovery")
        monitor.read()
        check(renderer.last?.samples == 1 && monitor.stopCalls == 0 && monitor.movie.playing,
              "valid recovery did not resume PiP sampling in the existing player")

        positive("Pre-handoff Wi-Fi")
        c.transition(peer: 1, path: .usb)
        check(c.liveConnectionID == departed && c.observedRates() == nil && renderer.last == nil,
              "healthy data handoff retired the UI connection or retained the former path's rates")
        baseline("Healthy Wi-Fi to USB handoff")
        monitor.read()
        check(renderer.last?.samples == 0 && monitor.stopCalls == 0 && monitor.movie.playing,
              "healthy handoff spliced PiP samples or stopped playback")
        observedIdle("Healthy Wi-Fi to USB handoff")
        monitor.movie.end()
        check(monitor.movie.consumePocket(active: true, running: true),
              "measurement resets altered the monitor’s pending expansion on the same relay")
        precondition(monitor.movie.begin(serving: true, foreground: true, mix: true))
        precondition(monitor.movie.requestPocket(running: true))

        positive("Before same-path reconnect")
        // No SwiftUI redraw or video timer between these events. The controller
        // that owns the connection must request PiP stop as soon as it retires.
        let stopsBeforeLoss = monitor.stopCalls
        c.transition(peer: 1, path: nil)
        check(monitor.stopCalls == stopsBeforeLoss + 1, "relay loss did not directly stop the current monitor")
        check(c.observedRates() == nil, "data loss kept a cached rate")
        advance(1_500, 1_300)
        c.transition(peer: 1, path: .usb)
        check(c.liveConnectionID != departed && c.observedRates() == nil, "same-path reconnect revived cached rates")
        baseline("USB rebound without an intervening timer tick")
        observedIdle("USB rebound")
        positive("Before client replacement")
        let stopsBeforeReplacement = monitor.stopCalls
        c.transition(peer: 2, path: .usb)
        check(monitor.stopCalls == stopsBeforeReplacement + 1, "replacement retained the old monitor without a view update")
        check(c.observedRates() == nil, "same transport carried rates from the prior client")
        baseline("Different client")
        observedIdle("Different client")

        c.transition(peer: 2, path: .bluetooth)
        baseline("First BLE stream")
        positive("First BLE stream")
        c.transition(peer: 2, path: .bluetooth, established: false)
        check(c.liveConnectionID == nil && c.observedRates() == nil, "unestablished BLE re-arm kept prior rates")
        check(c.activity.last?.health == .waiting && c.activity.last?.transport == nil,
              "unestablished BLE re-arm still advertised a serving sample scope")
        baseline("Unestablished BLE re-arm")
        c.transition(peer: 2, path: .bluetooth)
        baseline("Replacement BLE stream")
        observedIdle("Replacement BLE stream")
        // No path change: a timer can still be delayed by suspension, and
        // either counter can reset. Do not replay an old/averaged rate as current.
        positive("Before suspended sampler")
        let previousReadings = c.activity.rateReadings
        advance(1_000, 700); c.read(after: .seconds(12))
        check(c.observedRates() == nil && !c.activity.hasRate && c.activity.rateReadings == previousReadings,
              "suspended phone sampler displayed a rate spanning the gap")
        check(c.traffic.value.downloaded == bytes.value.rx, "gap erased current cumulative bytes")
        advance(40, 12); c.read(after: .seconds(2))
        check(c.observedRates()?.down == 20 && c.observedRates()?.up == 6,
              "next interval did not use the returning sample as its baseline")
        let beforeReset = c.activity.rateReadings
        bytes.value.tx = 1; bytes.value.rx += 30; c.read()
        check(c.observedRates() == nil && !c.activity.hasRate && c.activity.rateReadings == beforeReset,
              "one-sided counter reset produced live rates")
        c.read(after: .seconds(5))
        check(c.observedRates()?.up == 0 && c.observedRates()?.down == 0 && c.activity.hasRate,
              "a valid idle interval exactly at the cadence limit was not zero")
        let readingsAfterValidZero = c.activity.rateReadings
        c.read(after: .zero)
        check(c.activity.rateReadings == readingsAfterValidZero,
              "duplicate timer callback re-dated a stale Activity sample")
        check(!monitor.movie.consumePocket(active: true, running: true),
              "an old expansion request survived connection loss")

        if !failures.isEmpty { for item in failures { print("FAIL: " + item) }; exit(1) }
        print("PASS iOS rate provenance: cell/data/peer boundaries, gaps, resets, true zero, duplicate callbacks and immediate PiP retirement")
    }
}
