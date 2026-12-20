import XCTest
@testable import TopspotCore

final class OvernightL5RecoveryTests: XCTestCase {
    func testPreflightOnlyCancellationLeavesNoHelperFootprint() {
        var state = RoutingTrialFootprint.untouched
        state.stopRequested()
        XCTAssertTrue(state.allowsNewTrial)
        XCTAssertEqual(state.status("Relay unavailable."), "Relay unavailable.")
    }

    func testBeginSentButNoReplyCannotBeReportedAsCleanOrStartedAgain() {
        var state = RoutingTrialFootprint.untouched
        XCTAssertTrue(state.beginMayReachHelper())
        XCTAssertFalse(state.beginMayReachHelper())
        // Delivery, reply, and stop may race. No cleanup proof is supplied.
        state.stopRequested()
        state.stopRequested()
        XCTAssertEqual(state, .cleanupUnverified)
        XCTAssertFalse(state.beginMayReachHelper())
        XCTAssertEqual(state.status("Helper unregistered."),
                       "Helper unregistered. Network cleanup hasn’t been verified.")
    }
}
