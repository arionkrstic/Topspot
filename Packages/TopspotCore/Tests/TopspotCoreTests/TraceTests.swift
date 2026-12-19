import Foundation
import XCTest
import TopspotCore

final class TraceTests: XCTestCase {
    func testTimesAreRelativeAndBufferIsBounded() {
        var trace = TraceRecorder(capacity: 3, origin: 1_000)
        trace.record(.bluetooth(.poweredOn), now: 1_000.5)
        trace.record(.cellular(true), now: 1_001)
        trace.record(.dataLinkReady(.peerWiFi), now: 1_002.25)
        trace.record(.decision(accepted: true), now: 1_003)
        XCTAssertEqual(trace.all.map(\.t), [1, 2.25, 3])
        XCTAssertEqual(trace.dropped, 1)
    }

    func testRecoveryDurationDerivedFromStatus() {
        var trace = TraceRecorder(origin: 0)
        trace.record(status: .online(.peerWiFi), now: 1)
        trace.record(status: .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1), now: 10)
        trace.record(status: .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 2), now: 12)
        trace.record(status: .online(.peerWiFi), now: 14.5)
        XCTAssertEqual(trace.all.last, TraceEntry(t: 14.5, kind: "controlRecovered", value: "4.5 s"))
    }

    func testFreeTextNeverReachesTheTrace() {
        var trace = TraceRecorder(origin: 0)
        trace.record(.lifecycle("connected to example.com via 10.0.0.1"), now: 1)
        trace.record(.status(.offline(.peerRejectedMode("user@example.com"))), now: 2)
        let export = trace.exportJSONLines()
        XCTAssertFalse(export.contains("example.com"))
        XCTAssertFalse(export.contains("10.0.0.1"))
        XCTAssertTrue(export.contains(#""value":"other""#))
        XCTAssertEqual(export.split(separator: "\n").count, 2)
    }
}
