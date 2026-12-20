import XCTest
import TopspotCore

final class OvernightL4DemotionTests: XCTestCase {
    typealias Coordinator = TransportCoordinator<FixedRandom>

    private func idle(_ time: TimeInterval) -> DemandSample {
        DemandSample(time: time, offeredBytesPerSecond: 0, queuedBytes: 0)
    }

    /// A real policy-driven demotion decision, accepted by the gateway while Wi-Fi carries data.
    private func preparingBLE() throws -> Coordinator {
        var c = Coordinator(machine: makeMachine(), random: FixedRandom(value: 0.5))
        c.establishControl()
        let wifi = try XCTUnwrap(c.machine.pendingProposal)
        _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: true))), now: 0)
        _ = c.handle(.dataReady(.peerWiFi), now: 0)
        for second in 1...60 { XCTAssertTrue(c.observe(idle(Double(second))).isEmpty) }
        let ble = try XCTUnwrap(proposals(c.observe(idle(61))).first)
        XCTAssertEqual(ble.transport, .bluetooth)
        _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: ble.id, accepted: true))), now: 61)
        XCTAssertEqual(c.machine.candidate, .bluetooth)
        XCTAssertEqual(c.failedDemotionCount, 0)
        return c
    }

    func testFailedAcceptedBLESetupKeepsWiFiAndBacksOffExactlyOnce() throws {
        var c = try preparingBLE()
        _ = c.handle(.dataFailed(.bluetooth), now: 62)
        _ = c.handle(.dataFailed(.bluetooth), now: 62.1)
        XCTAssertEqual(c.status, .online(.peerWiFi))
        XCTAssertEqual(c.failedDemotionCount, 1)
        XCTAssertEqual(c.failedPromotionCount, 0)
        XCTAssertEqual(c.demotionRetryNotBefore, 63)
        XCTAssertTrue(proposals(c.observe(idle(62.5))).isEmpty, "do not drain power retrying an unusable candidate at each sample")
        XCTAssertEqual(proposals(c.observe(idle(63))).map(\.transport), [.bluetooth])
    }

    func testAcceptedBLEThatNeverComesReadyUsesTheSameBackoff() throws {
        var c = try preparingBLE()
        XCTAssertEqual(c.failedDemotionCount, 0)
        XCTAssertEqual(c.handle(.tick, now: 76), [.closeData(.bluetooth)])
        XCTAssertEqual(c.failedDemotionCount, 1)
        XCTAssertEqual(c.demotionRetryNotBefore, 77)
        XCTAssertEqual(c.status, .online(.peerWiFi))
        XCTAssertTrue(proposals(c.observe(idle(76.5))).isEmpty)
        XCTAssertEqual(proposals(c.observe(idle(77))).map(\.transport), [.bluetooth])
    }

    func testCancellationStaleFailureAndSuccessfulBindAreNotCharged() throws {
        var c = try preparingBLE()
        _ = c.handle(.dataFailed(.usb), now: 61.5)
        XCTAssertEqual(c.machine.candidate, .bluetooth)
        XCTAssertEqual(c.failedDemotionCount, 0)
        _ = c.handle(.userSelectMode(.peerWiFiOnly), now: 62)
        _ = c.handle(.dataFailed(.bluetooth), now: 62.1)
        XCTAssertEqual(c.failedDemotionCount, 0)
        var successful = try preparingBLE()
        _ = successful.handle(.dataReady(.bluetooth), now: 62)
        XCTAssertEqual(successful.status, .online(.bluetooth))
        XCTAssertEqual(successful.failedDemotionCount, 0)
        XCTAssertEqual(successful.demotionRetryNotBefore, -.infinity)
    }
}
