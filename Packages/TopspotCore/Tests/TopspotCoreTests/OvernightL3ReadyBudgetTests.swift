import XCTest
import TopspotCore

final class OvernightL3ReadyBudgetTests: XCTestCase {
    private let one = PeerAdvertisement(id: 1, interfaceName: "awdl0")
    private let two = PeerAdvertisement(id: 2, interfaceName: "llw0")

    func testReadyBeforeTimerButAtAttemptCutoffIsNotAdoptedAndMayRetry() {
        for readyAt in [106.0, 106.25] {
            var c = PeerCandidates<Int>(startedAt: 100)
            c.update([one], now: 100)
            XCTAssertEqual(c.next(now: 100), .dial(1))
            XCTAssertFalse(c.succeeded(1, now: readyAt))
            XCTAssertEqual(c.next(now: readyAt), .abandon(1))
            XCTAssertEqual(c.next(now: readyAt), .wait(until: readyAt + 1))
            XCTAssertEqual(c.next(now: readyAt + 1), .dial(1))
            XCTAssertTrue(c.succeeded(1, now: readyAt + 1.01))
            XCTAssertEqual(c.failureCounts[.timedOut], 1)
        }
    }

    func testReadyBeforeTimerButAtWholeArmCutoffCannotReviveTheArm() {
        for readyAt in [105.0, 105.5] {
            var c = PeerCandidates<Int>(configuration: .init(attemptTimeout: 9, deadline: 5), startedAt: 100)
            c.update([one], now: 100)
            XCTAssertEqual(c.next(now: 100), .dial(1))
            XCTAssertFalse(c.succeeded(1, now: readyAt))
            XCTAssertEqual(c.next(now: readyAt), .exhausted(.deadline))
            XCTAssertFalse(c.succeeded(1, now: readyAt + 1))
            XCTAssertEqual(c.attemptsMade, 1)
        }
    }

    func testLateReadyDoesNotRetireDifferentLiveAttempt() {
        var c = PeerCandidates<Int>(startedAt: 0)
        c.update([one], now: 0)
        XCTAssertEqual(c.next(now: 0), .dial(1))
        c.update([one, two], now: 3)
        XCTAssertEqual(c.next(now: 3), .dial(2))
        XCTAssertFalse(c.succeeded(1, now: 6))
        XCTAssertEqual(c.next(now: 6), .abandon(1))
        XCTAssertTrue(c.succeeded(2, now: 6))
        XCTAssertEqual(c.next(now: 6), .bound(2))
    }

    func testJustInTimeHandoffStaysAdmittedPastBothSetupTimers() {
        var c = PeerCandidates<Int>(configuration: .init(attemptTimeout: 6, deadline: 8), startedAt: 100)
        c.update([one], now: 100)
        XCTAssertEqual(c.next(now: 100), .dial(1))
        XCTAssertTrue(c.succeeded(1, now: 105.999))
        XCTAssertEqual(c.next(now: 109), .bound(1))
        XCTAssertTrue(c.failureCounts.isEmpty)
    }
}
