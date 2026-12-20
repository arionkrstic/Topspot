import XCTest
import TopspotCore

final class OvernightL3PeerRecoveryTests: XCTestCase {
    private let advertisement = PeerAdvertisement(id: 1, interfaceName: "awdl0")

    func testUnknownDoesNotAuthorizeButCanRedialAfterDelay() {
        var candidates = PeerCandidates<Int>(startedAt: 0)
        candidates.update([advertisement], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial(1))
        XCTAssertFalse(PathClassifier.accepts(.unknown, for: .peerWiFi))
        candidates.failed(1, PeerCandidateFailure(rejectedPath: .unknown), now: 1)
        XCTAssertEqual(candidates.inFlight, [], "original attempt has ended")
        XCTAssertEqual(candidates.next(now: 1), .wait(until: 2))
        XCTAssertEqual(candidates.next(now: 2), .dial(1))
        // A new attempt still must pass its own route and identity checks before success.
        candidates.succeeded(1)
        XCTAssertEqual(candidates.next(now: 3), .bound(1))
        XCTAssertEqual(candidates.attemptsMade, 2)
    }

    func testRepeatedUnknownConsumesTheOriginalAttemptBudget() {
        var candidates = PeerCandidates<Int>(configuration: .init(maximumAttempts: 2), startedAt: 0)
        candidates.update([advertisement], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial(1))
        candidates.failed(1, PeerCandidateFailure(rejectedPath: .unknown), now: 1)
        XCTAssertEqual(candidates.next(now: 2), .dial(1))
        candidates.failed(1, PeerCandidateFailure(rejectedPath: .unknown), now: 3)
        candidates.update([advertisement], now: 4)
        XCTAssertTrue(candidates.isRejected(1))
        XCTAssertEqual(candidates.next(now: 4), .exhausted(.attempts))
    }

    func testKnownNonpeerPathsCannotRetryInThisArm() {
        for path: ObservedPath in [.infrastructureWiFi, .personalHotspot, .cellular, .usb, .loopback] {
            var candidates = PeerCandidates<Int>(startedAt: 0)
            candidates.update([advertisement], now: 0)
            XCTAssertEqual(candidates.next(now: 0), .dial(1))
            XCTAssertFalse(PathClassifier.accepts(path, for: .peerWiFi))
            candidates.failed(1, PeerCandidateFailure(rejectedPath: path), now: 1)
            XCTAssertTrue(candidates.isRejected(1))
            candidates.update([advertisement], now: 2)
            XCTAssertEqual(candidates.next(now: 2), .wait(until: 30))
        }
    }

    func testDelayedRetryCannotOutliveWithdrawalOrSetupDeadline() {
        var candidates = PeerCandidates<Int>(configuration: .init(deadline: 2), startedAt: 0)
        candidates.update([advertisement], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial(1))
        candidates.failed(1, PeerCandidateFailure(rejectedPath: .unknown), now: 1)
        candidates.update([], now: 1)
        XCTAssertEqual(candidates.next(now: 1), .wait(until: 2))
        XCTAssertEqual(candidates.next(now: 2), .exhausted(.deadline))
        XCTAssertEqual(candidates.attemptsMade, 1)
    }
}
