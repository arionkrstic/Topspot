import XCTest
@testable import TopspotCore

final class OvernightL5LeaseTests: XCTestCase {
    func testExpiredHeartbeatCannotBeRevivedByAnEarlierQueuedSample() {
        var lease = RoutingLease()
        XCTAssertTrue(lease.begin(at: 4))
        XCTAssertTrue(lease.expired(at: 16))
        XCTAssertFalse(lease.renew(at: 15))
        XCTAssertTrue(lease.expired(at: 15))
    }

    func testOutOfOrderObservationRetiresInsteadOfRenewing() {
        var lease = RoutingLease()
        XCTAssertTrue(lease.begin(at: 20))
        XCTAssertFalse(lease.expired(at: 29))
        XCTAssertFalse(lease.renew(at: 27))
        XCTAssertTrue(lease.expired(at: 30))
    }

    func testPollingIsNotAHeartbeatAndLongSuspendExpires() {
        var lease = RoutingLease()
        XCTAssertTrue(lease.begin(at: 0))
        for second in 1...11 { XCTAssertFalse(lease.expired(at: Double(second))) }
        XCTAssertTrue(lease.expired(at: 12))
        XCTAssertFalse(lease.renew(at: 3600))
    }
}
