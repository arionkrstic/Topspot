import Foundation
import XCTest
import TopspotCore

/// `DemandMeter` with a fake clock: cadence, rates, counter restarts, gaps, delay, and the
/// difference between bytes offered and bytes a real BLE flow controller delivers.
final class DemandMeterTests: XCTestCase {

    private func reading(_ time: TimeInterval, up: UInt64, down: UInt64 = 0,
                         queued: Int = 0, age: TimeInterval = 0) -> DemandReading {
        DemandReading(time: time, bytesFromApps: up, bytesForApps: down, queuedBytes: queued, oldestQueuedAge: age)
    }

    /// A meter that has taken `first` as its baseline.
    private func startedMeter(_ first: DemandReading) -> DemandMeter {
        var meter = DemandMeter()
        _ = meter.record(first)
        return meter
    }

    func testLatestRateSurvivesEarlyReadButNotGapsOrReset() throws {
        var meter = startedMeter(reading(0, up: 0))
        XCTAssertNil(meter.latestMeasurement)
        let sample = try XCTUnwrap(meter.record(reading(1, up: 9_000, down: 8_000)))
        XCTAssertNil(meter.record(reading(1.2, up: 9_000, down: 8_000)))
        XCTAssertEqual(meter.latestMeasurement, sample)
        for time in [31.2, 61.2] {  // unattended cadence: no valid window, not a measured zero
            XCTAssertNil(meter.record(reading(time, up: 9_000, down: 8_000)))
            XCTAssertNil(meter.latestMeasurement)
        }
        _ = meter.record(reading(62.2, up: 9_000, down: 8_000))
        XCTAssertEqual(meter.latestMeasurement?.uplinkBytesPerSecond, 0)
        XCTAssertEqual(meter.latestMeasurement?.downlinkBytesPerSecond, 0)
        _ = meter.record(reading(0, up: 0))
        XCTAssertNil(meter.latestMeasurement, "backward clock starts a new baseline")
        _ = meter.record(reading(1, up: 5))
        XCTAssertEqual(meter.latestMeasurement?.uplinkBytesPerSecond, 5)
        meter.reset()
        XCTAssertNil(meter.latestMeasurement)
    }

    func testSteadyTrafficGivesOneSamplePerInterval() throws {
        var meter = DemandMeter()
        XCTAssertNil(meter.record(reading(0, up: 0)), "the first reading is the baseline")
        var samples: [DemandMeasurement] = []
        for second in 1...5 {
            let t = TimeInterval(second)
            if let m = meter.record(reading(t, up: UInt64(second) * 20_000, down: UInt64(second) * 10_000)) {
                samples.append(m)
            }
        }
        XCTAssertEqual(samples.map { $0.sample.time }, [1, 2, 3, 4, 5])
        for m in samples {
            XCTAssertEqual(m.sample.offeredBytesPerSecond, 30_000, accuracy: 1e-9)
            XCTAssertEqual(m.uplinkBytesPerSecond, 20_000, accuracy: 1e-9)
            XCTAssertEqual(m.downlinkBytesPerSecond, 10_000, accuracy: 1e-9)
            XCTAssertEqual(m.bytes, 30_000)
            XCTAssertEqual(m.window, 1, accuracy: 1e-9)
            XCTAssertNil(m.sample.interactiveLatency)
            XCTAssertFalse(m.counterReset)
        }
    }

    func testReadingsBetweenGridPointsAccumulateIntoTheNextSample() throws {
        var meter = startedMeter(reading(0, up: 0))
        XCTAssertNil(meter.record(reading(0.3, up: 1_000)))
        XCTAssertNil(meter.record(reading(0.6, up: 4_000, queued: 500, age: 0.1)))
        let m = try XCTUnwrap(meter.record(reading(1, up: 6_000, queued: 0)))
        XCTAssertEqual(m.sample.offeredBytesPerSecond, 6_000, accuracy: 1e-9)
        XCTAssertEqual(m.sample.queuedBytes, 0, "the latest queue, not a window maximum")
    }

    func testJitteryTimerKeepsTheFixedGrid() throws {
        var meter = startedMeter(reading(0, up: 0))
        // Grid points 1, 2, 3, 4, 5; a reading less than 0.25 s early takes its point.
        let times: [TimeInterval] = [1.02, 1.97, 3.0, 3.6, 4.4, 4.8]
        var emitted: [(TimeInterval, TimeInterval)] = []
        for (index, t) in times.enumerated() {
            if let m = meter.record(reading(t, up: UInt64(index + 1) * 1_000)) {
                emitted.append((m.sample.time, m.window))
            }
        }
        XCTAssertEqual(emitted.map { $0.0 }, [1.02, 1.97, 3.0, 4.4, 4.8])
        let windows = emitted.map { $0.1 }
        XCTAssertEqual(windows[0], 1.02, accuracy: 1e-9)
        XCTAssertEqual(windows[1], 0.95, accuracy: 1e-9)
        XCTAssertEqual(windows[2], 1.03, accuracy: 1e-9)
        XCTAssertEqual(windows[3], 1.4, accuracy: 1e-9, "3.6 was before grid point 4's window; 4.4 took point 4")
        XCTAssertEqual(windows[4], 0.4, accuracy: 1e-9, "4.8 is within a quarter interval of point 5")
    }

    func testLateReadingTakesThePointItPassedAndStaysOnTheGrid() throws {
        var meter = startedMeter(reading(0, up: 0))
        let late = try XCTUnwrap(meter.record(reading(3.5, up: 35_000)))
        XCTAssertEqual(late.window, 3.5, accuracy: 1e-9)
        XCTAssertEqual(late.sample.offeredBytesPerSecond, 10_000, accuracy: 1e-9, "averaged over the real window")
        XCTAssertNil(meter.record(reading(3.7, up: 36_000)), "point 4's window opens at 3.75")
        let next = try XCTUnwrap(meter.record(reading(4, up: 38_000)))
        XCTAssertEqual(next.window, 0.5, accuracy: 1e-9)
        XCTAssertEqual(next.bytes, 3_000)
    }

    func testCounterRestartCountsFromZero() throws {
        var meter = startedMeter(reading(0, up: 1_000, down: 9_000))
        let first = try XCTUnwrap(meter.record(reading(1, up: 5_000, down: 9_500)))
        XCTAssertEqual(first.bytes, 4_500)
        // The proxy is recreated between readings: both counters restart.
        XCTAssertNil(meter.record(reading(1.5, up: 200, down: 100)))
        let second = try XCTUnwrap(meter.record(reading(2, up: 6_200, down: 400)))
        XCTAssertEqual(second.uplinkBytesPerSecond, 6_200, accuracy: 1e-9, "200 after the restart, then 6 000")
        XCTAssertEqual(second.downlinkBytesPerSecond, 400, accuracy: 1e-9)
        XCTAssertTrue(second.counterReset)
        XCTAssertEqual(meter.counterResets, 2)
        let third = try XCTUnwrap(meter.record(reading(3, up: 7_200, down: 400)))
        XCTAssertFalse(third.counterReset)
        XCTAssertEqual(third.bytes, 1_000)
    }

    func testARestartedCounterThatOvertakesItsOldValueIsStillCounted() throws {
        var meter = startedMeter(reading(0, up: 10_000))
        XCTAssertNil(meter.record(reading(0.5, up: 0)))
        let m = try XCTUnwrap(meter.record(reading(1, up: 12_000)))
        XCTAssertEqual(m.bytes, 12_000, "not 2 000: the counter restarted at 0.5")
    }

    func testGapStartsANewBaselineInsteadOfSmearingBytes() throws {
        var meter = startedMeter(reading(0, up: 0))
        _ = try XCTUnwrap(meter.record(reading(1, up: 1_000)))
        // Suspended for 9 s; 900 KB were offered at some unknown point in between.
        XCTAssertNil(meter.record(reading(10, up: 901_000)))
        XCTAssertEqual(meter.gaps, 1)
        let m = try XCTUnwrap(meter.record(reading(11, up: 903_000)))
        XCTAssertEqual(m.sample.offeredBytesPerSecond, 2_000, accuracy: 1e-9)
        XCTAssertEqual(m.window, 1, accuracy: 1e-9)
    }

    func testClockGoingBackwardsStartsANewBaseline() throws {
        var meter = startedMeter(reading(5, up: 0))
        XCTAssertNil(meter.record(reading(4, up: 50_000)))
        XCTAssertEqual(meter.gaps, 1)
        let m = try XCTUnwrap(meter.record(reading(5, up: 51_000)))
        XCTAssertEqual(m.bytes, 1_000)
        XCTAssertNil(meter.record(reading(.nan, up: 99_000)), "non-finite times are ignored")
        let after = try XCTUnwrap(meter.record(reading(6, up: 52_000)))
        XCTAssertEqual(after.bytes, 1_000)
    }

    func testResetForgetsTheBaseline() throws {
        var meter = startedMeter(reading(0, up: 0))
        _ = meter.record(reading(0.5, up: 5_000))
        meter.reset()
        XCTAssertNil(meter.record(reading(1, up: 5_000)))
        let m = try XCTUnwrap(meter.record(reading(2, up: 6_000)))
        XCTAssertEqual(m.bytes, 1_000)
    }

    func testInteractiveLatencyAndQueueAge() throws {
        var meter = startedMeter(reading(0, up: 0))
        meter.noteInteractiveLatency(0.2)
        meter.noteInteractiveLatency(0.7)
        meter.noteInteractiveLatency(-1)
        meter.noteInteractiveLatency(.infinity)
        let measured = try XCTUnwrap(meter.record(reading(1, up: 100)))
        XCTAssertEqual(measured.sample.interactiveLatency, 0.7, "the window's largest")

        let none = try XCTUnwrap(meter.record(reading(2, up: 200, queued: 0, age: 3)))
        XCTAssertNil(none.sample.interactiveLatency, "a new window; age without a queue means nothing")
        XCTAssertEqual(none.oldestQueuedAge, 0)

        meter.noteInteractiveLatency(0.1)
        let queued = try XCTUnwrap(meter.record(reading(3, up: 300, queued: 4_000, age: 0.8)))
        XCTAssertEqual(queued.sample.interactiveLatency, 0.8, "queued data has waited at least this long")
        XCTAssertEqual(queued.sample.queuedBytes, 4_000)
        XCTAssertEqual(queued.oldestQueuedAge, 0.8)

        var plain = DemandMeter(configuration: DemandMeterConfiguration(queueAgeCountsAsDelay: false))
        _ = plain.record(reading(0, up: 0))
        let m = try XCTUnwrap(plain.record(reading(1, up: 0, queued: 4_000, age: 0.8)))
        XCTAssertNil(m.sample.interactiveLatency)
        XCTAssertEqual(m.oldestQueuedAge, 0.8)
    }

    func testInvalidConfigurationIsClamped() {
        let meter = DemandMeter(configuration: DemandMeterConfiguration(interval: 0, maximumGap: -1))
        XCTAssertEqual(meter.configuration.interval, 1)
        XCTAssertEqual(meter.configuration.maximumGap, 1)
    }

    /// An application writes 40 KB/s into a real `BLEFlowEndpoint` whose link carries only a
    /// few fragments per step. The meter reports what was offered; the link's own counter
    /// shows far less delivered; the real policy on BLE promotes.
    func testOfferedRateIsWhatAppsHandedOverNotWhatBLEDelivered() throws {
        // Plaintext credit, named explicitly: this test has no control session to seal grants.
        var (sender, receiver) = plaintextPair(writeLength: 185)
        var meter = DemandMeter()
        var policy = TransportPolicy()
        policy.activated(.bluetooth, at: 0)

        var accepted: UInt64 = 0
        var refused = 0
        var measurements: [DemandMeasurement] = []
        var recommendations: [PolicyRecommendation] = []
        var deliveredAtSample: [UInt64] = []
        let chunk = Data(repeating: 0x5A, count: 10_000)

        _ = meter.record(DemandReading(time: 0, bytesFromApps: 0, bytesForApps: 0))
        for step in 1...12 {
            let now = Double(step) * 0.25
            if try sender.enqueueDataStream(chunk, now: now) {
                accepted += UInt64(chunk.count)
            } else {
                refused += 1
            }
            // Grants flow back freely; data gets four fragments per step.
            while let grant = receiver.nextFragment() { _ = try sender.receive(grant, now: now) }
            for _ in 0..<4 {
                guard let fragment = sender.nextFragment() else { break }
                if try receiver.receive(fragment, now: now) == .dataAvailable {
                    while receiver.readData() != nil {}
                }
            }
            let flow = sender.metrics(now: now)
            let reading = DemandReading(time: now, bytesFromApps: accepted, bytesForApps: 0,
                                        queuedBytes: flow.queuedDataBytes, oldestQueuedAge: flow.oldestQueuedAge)
            if let m = meter.record(reading) {
                measurements.append(m)
                deliveredAtSample.append(flow.dataBytesSent)
                recommendations.append(policy.observe(m.sample, peerWiFiAvailable: true, bluetoothDataHealthy: true))
            }
        }

        XCTAssertEqual(measurements.map { $0.sample.time }, [1, 2, 3])
        let first = measurements[0]
        XCTAssertEqual(first.sample.offeredBytesPerSecond, 40_000, accuracy: 1e-9)
        XCTAssertLessThan(Double(deliveredAtSample[0]), 10_000, "BLE delivered a fraction of the offer")
        XCTAssertGreaterThan(first.sample.queuedBytes, 30_000)
        XCTAssertGreaterThan(refused, 0, "the bounded send buffer pushed back on the application")
        guard case .promote = recommendations[0] else {
            return XCTFail("the policy must see the demand behind a slow link: \(recommendations[0])")
        }
    }

    // MARK: - Gateway reports (D16)

    private func gatewayReport(_ internet: UInt64, span: UInt32 = 1_000, queued: UInt32 = 0,
                               ageMilliseconds: UInt32 = 0) -> GatewayDemandReport {
        GatewayDemandReport(queuedBytes: queued, oldestQueuedAgeMilliseconds: ageMilliseconds,
                            bytesFromInternet: internet, spanMilliseconds: span)
    }

    func testFreshGatewayReportGivesTheDownlinkRateAndAddsTheGatewayQueue() throws {
        var meter = startedMeter(reading(0, up: 0, down: 0))
        meter.noteGatewayReport(gatewayReport(1_000_000, span: 0), receivedAt: 0.2)
        let first = try XCTUnwrap(meter.record(reading(1, up: 2_000, down: 5_000, queued: 1_000, age: 0.1)))
        XCTAssertTrue(first.includesGatewayReport)
        XCTAssertEqual(first.downlinkBytesPerSecond, 5_000, accuracy: 1e-9, "no rate from a lone report: the Mac's own")

        // 120 000 bytes over the gateway's 2 s span; the gateway holds 50 000 bytes, the oldest 0.4 s.
        meter.noteGatewayReport(gatewayReport(1_120_000, span: 2_000, queued: 50_000, ageMilliseconds: 400), receivedAt: 1.5)
        let m = try XCTUnwrap(meter.record(reading(2, up: 4_000, down: 10_000, queued: 1_000, age: 0.1)))
        XCTAssertTrue(m.includesGatewayReport)
        XCTAssertEqual(m.downlinkBytesPerSecond, 60_000, accuracy: 1e-9, "the gateway's Internet-side rate")
        XCTAssertEqual(m.uplinkBytesPerSecond, 2_000, accuracy: 1e-9)
        XCTAssertEqual(m.sample.offeredBytesPerSecond, 62_000, accuracy: 1e-9)
        XCTAssertEqual(m.sample.queuedBytes, 51_000, "both ends' queues")
        XCTAssertEqual(m.gatewayQueuedBytes, 50_000)
        XCTAssertEqual(m.oldestQueuedAge, 0.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(m.sample.interactiveLatency), 0.4, accuracy: 1e-9)
        XCTAssertEqual(m.bytes, 7_000, "bytes still count what the Mac's applications saw")
        XCTAssertEqual(meter.gatewayReports, 2)
    }

    func testGatewayReportOlderThanThreeSecondsIsIgnored() throws {
        var meter = startedMeter(reading(2.5, up: 0))
        meter.noteGatewayReport(gatewayReport(0, span: 0), receivedAt: 0)
        meter.noteGatewayReport(gatewayReport(90_000, queued: 70_000, ageMilliseconds: 800), receivedAt: 0.5)
        // Received at 0.5: still fresh at 3.5, exactly 3 s later; stale at 4.5.
        let fresh = try XCTUnwrap(meter.record(reading(3.5, up: 0, down: 500)))
        XCTAssertTrue(fresh.includesGatewayReport)
        XCTAssertEqual(fresh.downlinkBytesPerSecond, 90_000, accuracy: 1e-9)
        XCTAssertEqual(fresh.sample.queuedBytes, 70_000)
        XCTAssertEqual(try XCTUnwrap(fresh.sample.interactiveLatency), 0.8, accuracy: 1e-9)
        let stale = try XCTUnwrap(meter.record(reading(4.5, up: 0, down: 1_500)))
        XCTAssertFalse(stale.includesGatewayReport)
        XCTAssertEqual(stale.downlinkBytesPerSecond, 1_000, accuracy: 1e-9, "the Mac's own counter")
        XCTAssertEqual(stale.sample.queuedBytes, 0)
        XCTAssertNil(stale.sample.interactiveLatency, "a stale queue age is not delay")

        var strict = DemandMeter(configuration: DemandMeterConfiguration(gatewayReportMaximumAge: 1))
        _ = strict.record(reading(0, up: 0))
        strict.noteGatewayReport(gatewayReport(5, queued: 10), receivedAt: 0)
        XCTAssertTrue(try XCTUnwrap(strict.record(reading(1, up: 0))).includesGatewayReport)
        XCTAssertFalse(try XCTUnwrap(strict.record(reading(2, up: 0))).includesGatewayReport, "configurable")
    }

    func testGatewayRateNeedsAPreviousReportASpanAndACounterThatDidNotRestart() throws {
        var meter = startedMeter(reading(0, up: 0))
        meter.noteGatewayReport(gatewayReport(50_000), receivedAt: 0.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(1, up: 0, down: 700))).downlinkBytesPerSecond, 700,
                       accuracy: 1e-9, "a first report has nothing to compare with, whatever its span")
        meter.noteGatewayReport(gatewayReport(90_000), receivedAt: 1.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(2, up: 0, down: 1_400))).downlinkBytesPerSecond, 40_000,
                       accuracy: 1e-9)
        meter.noteGatewayReport(gatewayReport(95_000, span: 0), receivedAt: 2.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(3, up: 0, down: 2_100))).downlinkBytesPerSecond, 700,
                       accuracy: 1e-9, "no span: the gateway cannot say when the bytes arrived")
        meter.noteGatewayReport(gatewayReport(10, span: 1_000), receivedAt: 3.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(4, up: 0, down: 2_800))).downlinkBytesPerSecond, 700,
                       accuracy: 1e-9, "the gateway's counter restarted: a new series")
        meter.noteGatewayReport(gatewayReport(20_010, span: 500), receivedAt: 4.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(5, up: 0, down: 3_500))).downlinkBytesPerSecond, 40_000,
                       accuracy: 1e-9)
    }

    func testForgettingOrResettingDropsGatewayReports() throws {
        var meter = startedMeter(reading(0, up: 0))
        meter.noteGatewayReport(gatewayReport(0, span: 0), receivedAt: 0)
        meter.noteGatewayReport(gatewayReport(60_000, queued: 1_000, ageMilliseconds: 10), receivedAt: 0.5)
        meter.forgetGatewayReports()
        let m = try XCTUnwrap(meter.record(reading(1, up: 0, down: 900)))
        XCTAssertFalse(m.includesGatewayReport)
        XCTAssertEqual(m.downlinkBytesPerSecond, 900, accuracy: 1e-9)

        // A report after forgetting starts a new series: no rate against the forgotten one.
        meter.noteGatewayReport(gatewayReport(120_000), receivedAt: 1.5)
        XCTAssertEqual(try XCTUnwrap(meter.record(reading(2, up: 0, down: 1_800))).downlinkBytesPerSecond, 900,
                       accuracy: 1e-9)

        meter.noteGatewayReport(gatewayReport(180_000), receivedAt: 2.5)
        meter.reset()
        _ = meter.record(reading(3, up: 0, down: 0))
        let after = try XCTUnwrap(meter.record(reading(4, up: 0, down: 300)))
        XCTAssertFalse(after.includesGatewayReport, "reset forgets gateway reports too")
        meter.noteGatewayReport(gatewayReport(1, span: 1_000), receivedAt: .nan)
        XCTAssertEqual(meter.gatewayReports, 4, "a report without a finite receive time is dropped")
    }

    // MARK: - Control latency probe

    func testProbePacesPingsAndMatchesOnlyTheOutstandingOne() throws {
        var probe = ControlLatencyProbe()
        XCTAssertNil(probe.pingIfDue(now: 0, eligible: false))
        let first = try XCTUnwrap(probe.pingIfDue(now: 1, eligible: true))
        XCTAssertNil(probe.pingIfDue(now: 1.5, eligible: true), "one outstanding at a time")
        XCTAssertNil(probe.pongReceived(ControlPing(id: first.id &+ 1), now: 1.2), "not the outstanding ping")
        XCTAssertEqual(try XCTUnwrap(probe.pongReceived(first, now: 1.3)), 0.3, accuracy: 1e-9)
        XCTAssertNil(probe.pongReceived(first, now: 1.4), "a repeated answer counts once")
        XCTAssertNil(probe.pingIfDue(now: 5.7, eligible: true), "at most every 5 s")
        let second = try XCTUnwrap(probe.pingIfDue(now: 5.75, eligible: true), "a timer a little early still probes")
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(probe.pingsSent, 2)
        XCTAssertEqual(probe.answered, 1)
    }

    func testUnansweredPingTimesOutAsAtLeastItsWait() throws {
        var probe = ControlLatencyProbe()
        let ping = try XCTUnwrap(probe.pingIfDue(now: 10, eligible: true))
        XCTAssertNil(probe.expire(now: 14.9))
        XCTAssertEqual(try XCTUnwrap(probe.expire(now: 15.5)), 5.5, accuracy: 1e-9)
        XCTAssertNil(probe.pongReceived(ping, now: 15.6), "too late: already given up")
        XCTAssertEqual(probe.timedOut, 1)
        XCTAssertNotNil(probe.pingIfDue(now: 15.6, eligible: true))

        probe.reset()
        XCTAssertFalse(probe.awaitingAnswer)
        XCTAssertNotNil(probe.pingIfDue(now: 15.7, eligible: true), "reset clears the pacing with the outstanding ping")
    }
}
