import XCTest
@testable import TopspotCore

final class RoutingSafetyTests: XCTestCase {
    func testOnlineDoesNotPromiseMacRouting() {
        for transport in [TransportKind.bluetooth, .peerWiFi, .usb] {
            let presentation = StatusPresentation(.online(transport))
            XCTAssertEqual(presentation.title, "Relay ready")
            XCTAssertTrue((presentation.detail ?? "").contains("Internet not verified"))
        }
    }
    func testNoImplicitStartAndNoAutomaticRearm() {
        var lease = RoutingLease()
        XCTAssertFalse(lease.renew(at: 1))
        XCTAssertTrue(lease.begin(at: 2))
        XCTAssertFalse(lease.begin(at: 3))
        XCTAssertTrue(lease.renew(at: 9))
        XCTAssertFalse(lease.expired(at: 15))
        XCTAssertTrue(lease.expired(at: 21))
        XCTAssertFalse(lease.renew(at: 21))
        XCTAssertFalse(lease.begin(at: 22))
    }
    func testHardCutoffEvenIfHeartbeatsContinue() {
        var lease = RoutingLease()
        XCTAssertTrue(lease.begin(at: 0))
        for tick in stride(from: 4, to: 60, by: 4) { XCTAssertTrue(lease.renew(at: Double(tick))) }
        XCTAssertTrue(lease.expired(at: 60))
        XCTAssertFalse(lease.renew(at: 60))
    }
    func testTrialGatesAndConnectionLoss() {
        for mask in 0..<16 {
            let ok = RoutingLease.permits(consent: mask & 1 != 0, ready: mask & 2 != 0,
                healthy: mask & 4 != 0, conflict: mask & 8 != 0)
            XCTAssertEqual(ok, mask == 7)
        }
    }
    func testDirectWiFiIsNotHealthEvidence() {
        XCTAssertFalse(RoutingLease.accepts(preflight: true, proxy: false, local: "192.168.0.1", remote: nil, port: nil))
        XCTAssertFalse(RoutingLease.accepts(preflight: true, proxy: true, local: nil, remote: "127.0.0.1", port: 9999))
        XCTAssertTrue(RoutingLease.accepts(preflight: true, proxy: true, local: nil, remote: "127.0.0.1", port: 17890))
        XCTAssertFalse(RoutingLease.accepts(preflight: false, proxy: false, local: "192.168.0.1", remote: nil, port: nil))
        XCTAssertFalse(RoutingLease.accepts(preflight: false, proxy: false, local: nil, remote: nil, port: nil))
        for ip in ["10.7.0.2", "fd00:7::2"] {
            XCTAssertTrue(RoutingLease.accepts(preflight: false, proxy: false, local: ip, remote: nil, port: nil))
        }
    }
    func testOnlyInterfaceBoundAdds() throws {
        for bad in ["en0", "utun", "utun1 -delete", "lo0", "utun-1"] {
            XCTAssertNil(TunnelPlan(interface: bad))
        }
        let steps = try XCTUnwrap(TunnelPlan(interface: "utun9")).steps
        XCTAssertEqual(steps.count, 6)
        let routes = steps.filter { $0.path == "/sbin/route" }
        XCTAssertEqual(routes.map { $0.args[4] }, ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"])
        for step in routes {
            XCTAssertEqual(step.args[2], "add")
            XCTAssertEqual(Array(step.args.suffix(2)), ["-interface", "utun9"])
        }
    }
}
