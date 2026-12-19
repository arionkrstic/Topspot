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
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
        XCTAssertNil(meter.record(reading(0.3, up: 1_000)))
        XCTAssertNil(meter.record(reading(0.6, up: 4_000, queued: 500, age: 0.1)))
        let m = try XCTUnwrap(meter.record(reading(1, up: 6_000, queued: 0)))
        XCTAssertEqual(m.sample.offeredBytesPerSecond, 6_000, accuracy: 1e-9)
        XCTAssertEqual(m.sample.queuedBytes, 0, "the latest queue, not a window maximum")
    }

    func testJitteryTimerKeepsTheFixedGrid() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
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
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
        let late = try XCTUnwrap(meter.record(reading(3.5, up: 35_000)))
        XCTAssertEqual(late.window, 3.5, accuracy: 1e-9)
        XCTAssertEqual(late.sample.offeredBytesPerSecond, 10_000, accuracy: 1e-9, "averaged over the real window")
        XCTAssertNil(meter.record(reading(3.7, up: 36_000)), "point 4's window opens at 3.75")
        let next = try XCTUnwrap(meter.record(reading(4, up: 38_000)))
        XCTAssertEqual(next.window, 0.5, accuracy: 1e-9)
        XCTAssertEqual(next.bytes, 3_000)
    }

    func testCounterRestartCountsFromZero() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 1_000, down: 9_000))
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
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 10_000))
        XCTAssertNil(meter.record(reading(0.5, up: 0)))
        let m = try XCTUnwrap(meter.record(reading(1, up: 12_000)))
        XCTAssertEqual(m.bytes, 12_000, "not 2 000: the counter restarted at 0.5")
    }

    func testGapStartsANewBaselineInsteadOfSmearingBytes() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
        _ = try XCTUnwrap(meter.record(reading(1, up: 1_000)))
        // Suspended for 9 s; 900 KB were offered at some unknown point in between.
        XCTAssertNil(meter.record(reading(10, up: 901_000)))
        XCTAssertEqual(meter.gaps, 1)
        let m = try XCTUnwrap(meter.record(reading(11, up: 903_000)))
        XCTAssertEqual(m.sample.offeredBytesPerSecond, 2_000, accuracy: 1e-9)
        XCTAssertEqual(m.window, 1, accuracy: 1e-9)
    }

    func testClockGoingBackwardsStartsANewBaseline() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(5, up: 0))
        XCTAssertNil(meter.record(reading(4, up: 50_000)))
        XCTAssertEqual(meter.gaps, 1)
        let m = try XCTUnwrap(meter.record(reading(5, up: 51_000)))
        XCTAssertEqual(m.bytes, 1_000)
        XCTAssertNil(meter.record(reading(.nan, up: 99_000)), "non-finite times are ignored")
        let after = try XCTUnwrap(meter.record(reading(6, up: 52_000)))
        XCTAssertEqual(after.bytes, 1_000)
    }

    func testResetForgetsTheBaseline() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
        _ = meter.record(reading(0.5, up: 5_000))
        meter.reset()
        XCTAssertNil(meter.record(reading(1, up: 5_000)))
        let m = try XCTUnwrap(meter.record(reading(2, up: 6_000)))
        XCTAssertEqual(m.bytes, 1_000)
    }

    func testInteractiveLatencyAndQueueAge() throws {
        var meter = DemandMeter()
        _ = meter.record(reading(0, up: 0))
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
        var sender = BLEFlowEndpoint(maximumWriteLength: 185)
        var receiver = BLEFlowEndpoint(maximumWriteLength: 185)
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
}
