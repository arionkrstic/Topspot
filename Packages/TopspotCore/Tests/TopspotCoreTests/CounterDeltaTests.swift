import Foundation
import XCTest
@testable import TopspotCore

/// docs/SIMPLIFY.md (AH): `DemandMeter` and `TraceAnalysis` share `counterIncrease`. These pin
/// its edge cases and that both callers still read restarts as before.
final class CounterDeltaTests: XCTestCase {
    private func assertStep(_ previous: UInt64?, _ current: UInt64, _ increase: UInt64, restarted: Bool,
                            file: StaticString = #filePath, line: UInt = #line) {
        let step = counterIncrease(from: previous, to: current)
        XCTAssertEqual(step.increase, increase, "\(String(describing: previous)) -> \(current)", file: file, line: line)
        XCTAssertEqual(step.restarted, restarted, "\(String(describing: previous)) -> \(current)", file: file, line: line)
    }

    func testNoPreviousReadingCountsFromZero() {
        assertStep(nil, 0, 0, restarted: false)
        assertStep(nil, 7, 7, restarted: false)
        assertStep(nil, .max, .max, restarted: false)
        assertStep(0, 7, 7, restarted: false)   // the same as a previous reading of zero
    }

    func testIncreasesAndStillCounters() {
        assertStep(5, 5, 0, restarted: false)
        assertStep(5, 12, 7, restarted: false)
        assertStep(0, .max, .max, restarted: false)
        assertStep(.max, .max, 0, restarted: false)
        assertStep(.max - 1, .max, 1, restarted: false)
    }

    /// A lower value is a restart from zero: all of it counts, what came before the restart is
    /// lost. A wrap past `UInt64.max` reads the same and under-counts.
    func testALowerValueIsARestart() {
        assertStep(5, 3, 3, restarted: true)
        assertStep(5, 0, 0, restarted: true)
        assertStep(.max, 0, 0, restarted: true)
        assertStep(.max - 1, 5, 5, restarted: true)   // a wrap: 7 really passed
        assertStep(1, 0, 0, restarted: true)
    }

    // MARK: Callers

    private func meterReading(_ time: TimeInterval, up: UInt64, down: UInt64) -> DemandReading {
        DemandReading(time: time, bytesFromApps: up, bytesForApps: down)
    }

    func testTheMeterCountsEachRestartedCounter() throws {
        var meter = DemandMeter()
        XCTAssertNil(meter.record(meterReading(0, up: .max - 10, down: .max)))
        let restarted = try XCTUnwrap(meter.record(meterReading(1, up: 5, down: 0)))
        XCTAssertEqual(restarted.bytes, 5)
        XCTAssertTrue(restarted.counterReset)
        XCTAssertEqual(meter.counterResets, 2, "each counter separately")
        let steady = try XCTUnwrap(meter.record(meterReading(2, up: 5, down: 9)))
        XCTAssertEqual(steady.bytes, 9)
        XCTAssertFalse(steady.counterReset)
        XCTAssertEqual(meter.counterResets, 2)
    }

    /// The trace counts a sample as a reset only when `tx` or `rx` restarted; a stall or grant
    /// counter that restarts alone is counted from zero but not reported as a reset.
    func testTheTraceCountsOnlyDataCounterRestarts() {
        func sample(_ t: Double, tx: Int, stalls: Int, grants: Int) -> [(Double, String, String)] {
            [(t, "bleFlow", "tx \(tx), rx 0, queue 0, age 0.0 s, stalls \(stalls)"),
             (t, "bleGrants", "grants tx/rx \(grants)/0, control bytes tx/rx 0/0")]
        }
        let trace = traceLines(sample(0, tx: 100, stalls: 3, grants: 4)
                               + sample(1, tx: 40, stalls: 3, grants: 4)     // tx restarted
                               + sample(2, tx: 90, stalls: 1, grants: 2))    // stalls and grants restarted
        let side = TraceAnalysis.bleFlow(of: TraceAnalysis.parse(jsonLines: trace), side: .client)
        XCTAssertEqual(side.samples, 3)
        XCTAssertEqual(side.counterResets, 1)
        XCTAssertEqual(side.bytesSent, 190, "100 from zero, 40 after the restart, then 50")
        XCTAssertEqual(side.creditStalls, 4, "3 from zero, then 1 after the restart")
        XCTAssertEqual(side.grantsSent, 6, "4 from zero, then 2 after the restart")
    }
}
