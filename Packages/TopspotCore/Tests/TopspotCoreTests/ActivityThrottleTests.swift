import XCTest
import TopspotCore

final class ActivityThrottleTests: XCTestCase {
    private func summary(_ health: GatewaySummary.Health = .serving, transport: TransportKind? = .peerWiFi,
                         clients: Int = 1, rate: Double = 10_000, bytes: Int64 = 1_000) -> GatewaySummary {
        GatewaySummary(clients: clients, transport: transport, health: health, bytesPerSecond: rate, sessionBytes: bytes)
    }

    func testStateChangesPushImmediately() {
        var throttle = ActivityThrottle()
        XCTAssertTrue(throttle.shouldPush(summary(), now: 0))
        XCTAssertTrue(throttle.shouldPush(summary(.reconnecting), now: 1))
        XCTAssertTrue(throttle.shouldPush(summary(.reconnecting, transport: .bluetooth), now: 2))
        XCTAssertTrue(throttle.shouldPush(summary(.reconnecting, transport: .bluetooth, clients: 0), now: 3))
    }

    func testNumbersAreThrottled() {
        var throttle = ActivityThrottle(minimumInterval: 30)
        XCTAssertTrue(throttle.shouldPush(summary(bytes: 1_000), now: 0))
        XCTAssertFalse(throttle.shouldPush(summary(bytes: 5_000), now: 29.9))
        XCTAssertTrue(throttle.shouldPush(summary(bytes: 5_000), now: 30))
        XCTAssertFalse(throttle.shouldPush(summary(bytes: 5_000), now: 90), "nothing changed")
        XCTAssertFalse(throttle.shouldPush(summary(rate: 20_000, bytes: 5_000), now: 120), "same bucket")
        XCTAssertTrue(throttle.shouldPush(summary(rate: 2_000_000, bytes: 5_000), now: 121))
    }

    func testBucketsAndStaleness() {
        for invalid: Double in [.nan, .infinity, -.infinity, -1, 1e18] {
            XCTAssertEqual(GatewaySummary.bucket(invalid), "Unavailable")
        }
        var throttle = ActivityThrottle()
        XCTAssertFalse(throttle.shouldPush(summary(), now: .nan))
        XCTAssertTrue(throttle.shouldPush(summary(), now: 10))
        XCTAssertFalse(throttle.shouldPush(summary(.reconnecting), now: 9))
        XCTAssertTrue(throttle.shouldPush(summary(.reconnecting), now: 11))
        XCTAssertEqual(GatewaySummary.bucket(0), "Idle")
        XCTAssertEqual(GatewaySummary.bucket(999), "Idle")
        XCTAssertEqual(GatewaySummary.bucket(1_000), "Light")
        XCTAssertEqual(GatewaySummary.bucket(50_000), "Moderate")
        XCTAssertEqual(GatewaySummary.bucket(1_000_000), "Heavy")
        XCTAssertEqual(ActivityThrottle(staleAfter: 120).staleDate(now: 10), 130)
    }
}
