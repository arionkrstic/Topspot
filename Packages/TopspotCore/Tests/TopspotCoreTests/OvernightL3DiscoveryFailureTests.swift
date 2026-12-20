import XCTest
import TopspotCore

final class OvernightL3DiscoveryFailureTests: XCTestCase {
    private func ad(_ id: Int) -> PeerAdvertisement<Int> {
        PeerAdvertisement(id: id, interfaceName: "awdl0")
    }

    func testNoCandidateAndNoFurtherEventsCannotSpendTheRestOfTheSetupWindow() {
        var c = PeerCandidates<Int>(startedAt: 0)
        c.discoveryFailed()
        XCTAssertEqual(c.next(now: 0.25), .exhausted(.discoveryUnavailable))
    }

    func testDeadBrowserWithNoDialsExhaustsImmediately() {
        var c = PeerCandidates<Int>(startedAt: 0)
        c.discoveryFailed()
        c.update([ad(1)], now: 0.1) // queued result from the dead browser
        XCTAssertEqual(c.next(now: 0.1), .exhausted(.discoveryUnavailable))
        XCTAssertEqual(c.attemptsMade, 0)
    }

    func testKnownLiveAttemptCanBindAfterDiscoveryFails() {
        var c = PeerCandidates<Int>(configuration: .init(maximumConcurrent: 1), startedAt: 0)
        c.update([ad(1), ad(2)], now: 0)
        XCTAssertEqual(c.next(now: 0), .dial(1))
        c.discoveryFailed()
        XCTAssertEqual(c.next(now: 1), .wait(until: 6))
        c.succeeded(1)
        XCTAssertEqual(c.next(now: 2), .bound(1))
        XCTAssertEqual(c.attemptsMade, 1)
    }

    func testDeadBrowserCannotRedialOrUseOldAdvertisementAfterLastAttemptFails() {
        var c = PeerCandidates<Int>(configuration: .init(maximumConcurrent: 1), startedAt: 0)
        c.update([ad(1), ad(2)], now: 0)
        XCTAssertEqual(c.next(now: 0), .dial(1))
        c.discoveryFailed()
        c.discoveryFailed()
        c.failed(1, .connectionFailed, now: 1)
        c.update([ad(3)], now: 1)
        XCTAssertEqual(c.next(now: 1), .exhausted(.discoveryUnavailable))
        XCTAssertEqual(c.attemptsMade, 1)
    }

    func testHungAttemptStillExpiresAfterBrowserCloses() {
        var c = PeerCandidates<Int>(startedAt: 0)
        c.update([ad(1)], now: 0)
        XCTAssertEqual(c.next(now: 0), .dial(1))
        c.discoveryFailed()
        XCTAssertEqual(c.next(now: 6), .abandon(1))
        XCTAssertEqual(c.next(now: 6), .exhausted(.discoveryUnavailable))
    }
}
