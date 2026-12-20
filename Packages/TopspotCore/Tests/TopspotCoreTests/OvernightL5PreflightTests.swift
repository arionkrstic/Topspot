import XCTest
@testable import TopspotCore

final class OvernightL5PreflightTests: XCTestCase {
    func testDelayedSuccessCannotArmOrRenew() {
        // Measure from the start of the probe, not the time its callback finally runs.
        for age in [Duration.milliseconds(-1), .seconds(6), .seconds(20), .seconds(3600)] {
            XCTAssertFalse(RoutingLease.permits(consent: true, ready: true, healthy: true,
                                                conflict: false, probeAge: age))
        }
        for age in [Duration.zero, .milliseconds(5999)] {
            XCTAssertTrue(RoutingLease.permits(consent: true, ready: true, healthy: true,
                                               conflict: false, probeAge: age))
        }
    }

    func testRelayProofMayExpireDuringRegistration() {
        let fast: Duration = .seconds(1)
        XCTAssertTrue(RoutingLease.permits(consent: true, ready: true, healthy: true,
                                           conflict: false, probeAge: fast))
        XCTAssertFalse(RoutingLease.permits(consent: true, ready: true, healthy: true,
                                            conflict: false, probeAge: fast + .seconds(5)))
        XCTAssertFalse(RoutingLease.permits(consent: true, ready: false, healthy: true,
                                            conflict: false, probeAge: fast))
    }
}
