import XCTest
import TopspotCore

/// No radios, network monitors or timing sleeps. These are the gateway's local transitions,
/// not proof of a carrier path. The peer's own CONNECT is still a separate check.
final class OvernightL2GatewayRetirementTests: XCTestCase {
    func testCellularAndCapabilityChangesWaitForCurrentControlAuthentication() {
        var g = authenticatedGateway(cellular: true, servingPeerWiFi: true)
        _ = g.handle(.controlLost, now: 1)
        _ = g.handle(.controlConnected, now: 2)
        // An old client still owns live data during grace. A newly connected control
        // session isn't its proof and must not receive a capability or cellular update.
        XCTAssertEqual(g.handle(.cellularChanged(false), now: 3), [])
        XCTAssertEqual(g.handle(.localTransportsChanged([.peerWiFi]), now: 3), [])
        XCTAssertEqual(g.handle(.clientAuthenticated(mac), now: 4), [
            .send(.capabilities(CapabilityAdvert(dataTransports: [.peerWiFi]))),
            .send(.gatewayStatus(GatewayStatus(cellularAvailable: false))),
        ])
        XCTAssertEqual(g.handle(.cellularChanged(true), now: 5),
                       [.send(.gatewayStatus(GatewayStatus(cellularAvailable: true)))])
        XCTAssertEqual(g.handle(.cellularChanged(true), now: 6), [])
    }

    func testRecoveryCannotTraceAFlowingPathWhileCellularIsDown() {
        var g = authenticatedGateway(cellular: true, servingPeerWiFi: true)
        _ = g.handle(.controlLost, now: 2)
        XCTAssertEqual(GatewayDriver.traceStatus(of: g, cellular: g.cellularAvailable),
                       .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 0))
        _ = g.handle(.cellularChanged(false), now: 3)
        XCTAssertEqual(g.active, .peerWiFi, "the local link can still be held for recovery")
        XCTAssertEqual(GatewayDriver.traceStatus(of: g, cellular: g.cellularAvailable),
                       .controlRecovering(dataStillFlowing: nil, attempt: 0))
    }

    func testStopDuringControlRecoveryDoesNotSendToUnprovenLink() {
        var g = authenticatedGateway(cellular: true, servingPeerWiFi: true)
        _ = g.handle(.controlLost, now: 2)
        _ = g.handle(.controlConnected, now: 3)
        XCTAssertEqual(g.handle(.userStop, now: 4),
                       [.closeData(.peerWiFi), .disconnectControl, .stopAdvertising])
        XCTAssertEqual(g.status, .stopped)
    }

    func testUSBDetachWithMatchingActiveAndRearmClosesExactlyOnce() {
        var g = authenticatedGateway()
        _ = g.handle(.usbAttachment(true), now: 0)
        _ = g.handle(propose(1, .usbOnly, .usb), now: 1)
        _ = g.handle(.dataLinkBound(.usb), now: 2)
        _ = g.handle(propose(2, .usbOnly, .usb), now: 3)
        XCTAssertEqual(g.active, .usb)
        XCTAssertEqual(g.armed, .usb)
        XCTAssertEqual(g.handle(.usbAttachment(false), now: 4), [.closeData(.usb)])
        XCTAssertNil(g.armed)
        XCTAssertNil(g.active)
        XCTAssertNil(g.armedDeadline)
        XCTAssertEqual(g.handle(.usbAttachment(false), now: 5), [])
    }

    func testRemovedActiveCapabilityCannotRemainServing() {
        var g = authenticatedGateway(cellular: true, servingPeerWiFi: true)
        _ = g.handle(propose(3, .auto, .peerWiFi), now: 2)
        let remaining: Set<TransportKind> = [.bluetooth]
        XCTAssertEqual(g.handle(.localTransportsChanged(remaining), now: 3),
                       [.send(.capabilities(CapabilityAdvert(dataTransports: remaining))), .closeData(.peerWiFi)])
        XCTAssertNil(g.active)
        XCTAssertNil(g.armed)
        XCTAssertEqual(g.status, .clientConnected(mac))
        // Ordinary rebind is still possible on a different supported transport.
        _ = g.handle(propose(4, .auto, .bluetooth), now: 4)
        _ = g.handle(.dataLinkBound(.bluetooth), now: 5)
        XCTAssertEqual(g.status, .serving(mac, .bluetooth))
    }
}
