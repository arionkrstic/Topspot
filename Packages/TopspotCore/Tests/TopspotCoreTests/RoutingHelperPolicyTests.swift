import XCTest
@testable import TopspotCore

final class RoutingHelperPolicyTests: XCTestCase {
    func testNoStartWithoutReceiptAndNoSecondStartOrReopeningAfterError() {
        var state = RoutingLaunchHandshake()
        XCTAssertFalse(state.claimStart())
        XCTAssertTrue(state.identify())
        XCTAssertTrue(state.identify())
        XCTAssertTrue(state.claimStart())
        XCTAssertFalse(state.claimStart())
        XCTAssertFalse(state.identify())
        state.end()
        XCTAssertFalse(state.claimStart())
        var earlyFailure = RoutingLaunchHandshake()
        earlyFailure.end()
        XCTAssertFalse(earlyFailure.identify())
        XCTAssertFalse(earlyFailure.claimStart())
    }
    func testConnectWaitsForApprovalAndNeverReregisters() throws {
        var state = RoutingHelperRegistration.notInstalled
        var requests = 0
        func connect() throws -> RoutingHelperRegistration {
            try RoutingHelperPolicy.prepare(supported: true, status: { state }) {
                requests += 1; state = .awaitingApproval
            }
        }
        XCTAssertEqual(try connect(), .awaitingApproval)
        XCTAssertEqual(try connect(), .awaitingApproval)
        state = .installed
        XCTAssertEqual(try connect(), .installed)
        XCTAssertEqual(try connect(), .installed)
        XCTAssertEqual(requests, 1)
    }
    func testUnsupportedMissingAndFailedRegistrationNeverBecomeInstalled() {
        for state in [RoutingHelperRegistration.notInstalled, .unavailable, .installed] {
            XCTAssertThrowsError(try RoutingHelperPolicy.prepare(supported: false, status: { state }) { XCTFail() })
        }
        XCTAssertThrowsError(try RoutingHelperPolicy.prepare(supported: true, status: { .unavailable }) { XCTFail() })
        XCTAssertThrowsError(try RoutingHelperPolicy.prepare(supported: true, status: { .notInstalled }) {})
        XCTAssertThrowsError(try RoutingHelperPolicy.prepare(supported: true, status: { .notInstalled }) {
            throw RoutingHelperPolicy.Failure.registration
        })
    }
    func testRegistrationErrorUsesObservedStateNotErrorCode() throws {
        var state = RoutingHelperRegistration.notInstalled
        XCTAssertEqual(try RoutingHelperPolicy.prepare(supported: true, status: { state }) {
            state = .awaitingApproval; throw RoutingHelperPolicy.Failure.registration
        }, .awaitingApproval)
    }
    func testOwnerCanRenewForDaysButCannotReviveAfterLoss() {
        var lease = RoutingOwnerLease()
        XCTAssertFalse(lease.alive(at: 0)); XCTAssertTrue(lease.begin(at: 0))
        XCTAssertFalse(lease.begin(at: 1))
        for t in stride(from: 2, through: 172800, by: 2) {
            XCTAssertTrue(lease.alive(at: Double(t), renew: true))
        }
        XCTAssertTrue(lease.alive(at: 172814))
        XCTAssertFalse(lease.alive(at: 172815, renew: true))
        XCTAssertFalse(lease.alive(at: 172816, renew: true))
        XCTAssertFalse(lease.begin(at: 172816))
    }
    func testEndClockRegressionAndNonfiniteObservationAreTerminal() {
        for sample in [Double.nan, .infinity, 7] {
            var lease = RoutingOwnerLease()
            XCTAssertTrue(lease.begin(at: 6))
            XCTAssertTrue(lease.alive(at: 8))
            XCTAssertFalse(lease.alive(at: sample, renew: true))
            XCTAssertFalse(lease.alive(at: 9, renew: true))
        }
        var lease = RoutingOwnerLease()
        XCTAssertFalse(lease.begin(at: .nan)); XCTAssertTrue(lease.begin(at: 0)); lease.end()
        XCTAssertFalse(lease.alive(at: 1, renew: true)); XCTAssertFalse(lease.begin(at: 2))
    }
}
