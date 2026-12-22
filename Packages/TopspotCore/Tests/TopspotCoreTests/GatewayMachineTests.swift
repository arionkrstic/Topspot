import Foundation
import XCTest
import TopspotCore

final class GatewayMachineTests: XCTestCase {
    /// Started with the control link up, before authentication.
    private func controlUp(_ paired: Set<PeerID>, _ transports: Set<TransportKind>) -> GatewayMachine {
        var gateway = GatewayMachine(pairedClients: paired, localTransports: transports)
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        return gateway
    }

    /// `mac` and `otherMac` paired, cellular on and `mac` authenticated at t = 0.
    private func connected(transports: Set<TransportKind> = everything) -> GatewayMachine {
        authenticatedGateway(paired: [mac, otherMac], transports: transports, cellular: true)
    }

    /// `connected()`, then serving `mac` over peer Wi-Fi from proposal 1 at t = 1.
    private func servingPeerWiFi() -> GatewayMachine {
        authenticatedGateway(paired: [mac, otherMac], cellular: true, servingPeerWiFi: true)
    }

    private func decision(_ effects: [GatewayEffect]) -> ModeDecision? {
        for effect in effects { if case .send(.modeDecision(let d)) = effect { return d } }
        return nil
    }

    func testStartAdvertisesAndStopEndsEverything() {
        var gateway = connected()
        _ = gateway.handle(propose(1, .auto, .peerWiFi), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 2)
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
        XCTAssertEqual(gateway.handle(.userStop, now: 3),
                       [.send(.goodbye), .closeData(.peerWiFi), .disconnectControl, .stopAdvertising])
        XCTAssertEqual(gateway.status, .stopped)
    }

    func testTransferFinishRequiresLiveSessionAndOriginalWork() {
        var gateway = servingPeerWiFi()
        func eligible(active: Int = 1, new: Int = 0, progress: Bool = true) -> Bool {
            gateway.canFinishTransfer(openConnections: active, newConnections: new, progressing: progress)
        }
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(active: 0))
        XCTAssertFalse(eligible(progress: false))
        XCTAssertFalse(eligible(new: 1), "new work alone cannot extend the request")
        XCTAssertFalse(eligible(active: 2, new: 1), "one idle original plus new traffic is not evidence")
        XCTAssertFalse(eligible(new: -1))
        _ = gateway.handle(.cellularChanged(false), now: 3)
        XCTAssertFalse(eligible())
        _ = gateway.handle(.cellularChanged(true), now: 4)
        _ = gateway.handle(.controlLost, now: 5)
        XCTAssertFalse(eligible())
        _ = gateway.handle(.userStop, now: 6)
        XCTAssertFalse(eligible())
    }

    func testForegroundPreservesLiveLinkAndStopWins() {
        var gateway = servingPeerWiFi()
        XCTAssertEqual(gateway.handle(.background, now: 3), [])
        XCTAssertEqual(gateway.handle(.foreground, now: 40), [])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
        _ = gateway.handle(.background, now: 41)
        _ = gateway.handle(.userStop, now: 42)
        XCTAssertEqual(gateway.handle(.foreground, now: 43), [])
        XCTAssertEqual(gateway.status, .stopped)
    }

    func testForegroundRecoversInterruptedLinkWithoutSendingStop() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.background, now: 3)
        _ = gateway.handle(.dataLinkClosed(.peerWiFi), now: 4)
        XCTAssertEqual(gateway.handle(.foreground, now: 8), [.disconnectControl])
        XCTAssertEqual(gateway.status, .waitingForClient)
        XCTAssertTrue(gateway.running)
        XCTAssertNil(gateway.client)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 9), [.closeData(.peerWiFi)])
        _ = gateway.handle(.controlConnected, now: 10)
        _ = gateway.handle(.clientAuthenticated(mac), now: 11)
        XCTAssertEqual(gateway.status, .clientConnected(mac))
    }

    func testForegroundAllowsReplacementButRetiresExpiredAttempt() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.background, now: 3)
        _ = gateway.handle(.dataLinkClosed(.peerWiFi), now: 4)
        _ = gateway.handle(propose(2, .auto, .peerWiFi), now: 5)
        var late = gateway
        XCTAssertEqual(gateway.handle(.foreground, now: 24), [])
        XCTAssertEqual(gateway.armed, .peerWiFi)
        XCTAssertEqual(late.handle(.foreground, now: 25), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertNil(late.nextDeadline)
    }

    func testForegroundReassertsDiscoveryAndHonorsGrace() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.background, now: 3)
        _ = gateway.handle(.controlLost, now: 4)
        var late = gateway
        XCTAssertEqual(gateway.handle(.foreground, now: 33), [.startAdvertising])
        XCTAssertEqual(gateway.status, .controlRecovering(mac))
        XCTAssertEqual(late.handle(.foreground, now: 34), [.closeData(.peerWiFi), .startAdvertising])
        XCTAssertEqual(late.status, .waitingForClient)
    }

    func testForegroundDoesNotResetNewControlOrPairing() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.background, now: 3)
        _ = gateway.handle(.dataLinkClosed(.peerWiFi), now: 4)
        var pairing = gateway
        _ = pairing.handle(.pairingInProgress(true), now: 5)
        XCTAssertEqual(pairing.handle(.foreground, now: 6), [])
        _ = gateway.handle(.controlLost, now: 5)
        _ = gateway.handle(.controlConnected, now: 6)
        _ = gateway.handle(.clientAuthenticated(otherMac), now: 7)
        XCTAssertEqual(gateway.handle(.foreground, now: 8), [])
        XCTAssertEqual(gateway.status, .clientConnected(otherMac))
    }

    func testNothingIsAnsweredBeforeAuthentication() {
        var gateway = controlUp([mac], [.peerWiFi])
        let effects = gateway.handle(propose(1, .auto, .peerWiFi), now: 0)
        XCTAssertEqual(effects, [])
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 0), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .authenticating)
    }

    func testUnpairedClientIsIgnored() {
        var gateway = controlUp([mac], [.peerWiFi])
        XCTAssertEqual(gateway.handle(.clientAuthenticated(PeerID("stranger")), now: 0), [])
        XCTAssertNil(gateway.client)
    }

    func testAuthenticationAdvertisesCapabilitiesAndCellular() {
        var gateway = controlUp([mac], [.peerWiFi, .bluetooth])
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 0), [
            .send(.capabilities(CapabilityAdvert(dataTransports: [.peerWiFi, .bluetooth]))),
            .send(.gatewayStatus(GatewayStatus(cellularAvailable: false))),
        ])
    }

    func testAcceptedProposalArmsOnlyThatPath() {
        var gateway = connected()
        let effects = gateway.handle(propose(4, .auto, .peerWiFi), now: 1)
        XCTAssertEqual(effects, [.armData(.peerWiFi), .send(.modeDecision(ModeDecision(proposalID: 4, accepted: true))),
                                 .wake(at: 21)], "armed with its setup deadline (D1.5)")
        XCTAssertEqual(gateway.armedDeadline, 21)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.bluetooth), now: 2), [.closeData(.bluetooth)])
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 2), [])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    func testRefusesProposalsOutsideModeOrCapability() {
        var gateway = connected(transports: [.peerWiFi, .usb])
        XCTAssertEqual(decision(gateway.handle(propose(1, .auto, .usb), now: 1))?.accepted, false)
        XCTAssertEqual(decision(gateway.handle(propose(2, .bluetoothOnly, .bluetooth), now: 1))?.accepted, false)
        XCTAssertEqual(decision(gateway.handle(propose(3, .usbOnly, .usb), now: 1))?.accepted, false, "no cable")
        _ = gateway.handle(.usbAttachment(true), now: 2)
        XCTAssertEqual(decision(gateway.handle(propose(4, .usbOnly, .usb), now: 2))?.accepted, true)
        XCTAssertNil(gateway.active)
    }

    func testMakeBeforeBreakMigration() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(propose(2, .auto, .bluetooth), now: 10)
        XCTAssertEqual(gateway.active, .peerWiFi)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.bluetooth), now: 11), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .serving(mac, .bluetooth))
    }

    func testCellularChangesAreReportedOverControl() {
        var gateway = connected()
        XCTAssertEqual(gateway.handle(.cellularChanged(false), now: 1), [.send(.gatewayStatus(GatewayStatus(cellularAvailable: false)))])
        XCTAssertEqual(gateway.handle(.cellularChanged(false), now: 2), [])
    }

    func testControlLossBoundsLiveDataAndAnotherClientCannotTakeOver() {
        var gateway = servingPeerWiFi()
        XCTAssertEqual(gateway.handle(.controlLost, now: 5), [.wake(at: 35)])
        XCTAssertEqual(gateway.status, .controlRecovering(mac))
        _ = gateway.handle(.controlConnected, now: 6)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(otherMac), now: 6), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertNil(gateway.active)
    }

    func testLiveDataClosesAfterGrace() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.controlLost, now: 5)
        XCTAssertEqual(gateway.handle(.tick, now: 34), [])
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .waitingForClient)
    }

    func testSameClientRecoversWithinGrace() {
        var gateway = servingPeerWiFi()
        _ = gateway.handle(.controlLost, now: 5)
        _ = gateway.handle(.controlConnected, now: 8)
        _ = gateway.handle(.clientAuthenticated(mac), now: 8)
        XCTAssertEqual(gateway.handle(.tick, now: 100), [])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    func testRevocationClosesClientImmediately() {
        var gateway = servingPeerWiFi()
        XCTAssertEqual(gateway.handle(.clientRevoked(mac), now: 2), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertFalse(gateway.pairedClients.contains(mac))
        _ = gateway.handle(.controlConnected, now: 3)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 3), [])
    }

    func testCableRemovalClosesUSBPath() {
        var gateway = connected()
        _ = gateway.handle(.usbAttachment(true), now: 0)
        _ = gateway.handle(propose(1, .usbOnly, .usb), now: 1)
        _ = gateway.handle(.dataLinkBound(.usb), now: 1)
        XCTAssertEqual(gateway.handle(.usbAttachment(false), now: 2), [.closeData(.usb)])
        XCTAssertEqual(gateway.status, .clientConnected(mac))
    }

    func testNewlyPairedClientCanAuthenticate() {
        var gateway = controlUp([], [.peerWiFi])
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 0), [])
        _ = gateway.handle(.clientPaired(mac), now: 1)
        XCTAssertFalse(gateway.handle(.clientAuthenticated(mac), now: 1).isEmpty)
        XCTAssertEqual(gateway.client, mac)
    }

    func testControlWhenStoppedIsRefused() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: [.peerWiFi])
        XCTAssertEqual(gateway.handle(.controlConnected, now: 0), [.disconnectControl])
    }

    // MARK: - Gateway demand reports and control pings (D16)

    private func sample(_ time: TimeInterval, _ internet: UInt64, queued: Int = 0, age: TimeInterval = 0) -> GatewayEvent {
        .demandSampled(GatewayDemandReading(time: time, bytesFromInternet: internet, queuedBytes: queued, oldestQueuedAge: age))
    }

    private func report(_ effects: [GatewayEffect]) -> GatewayDemandReport? {
        for effect in effects { if case .send(.gatewayDemand(let r)) = effect { return r } }
        return nil
    }

    func testDemandReportsGoOnlyToTheAuthenticatedClientThatAdvertisedThem() throws {
        var stopped = GatewayMachine(pairedClients: [mac], localTransports: [.bluetooth])
        XCTAssertEqual(stopped.handle(sample(0, 0), now: 0), [], "not running")
        _ = stopped.handle(.userStart, now: 0)
        _ = stopped.handle(.controlConnected, now: 0)
        XCTAssertEqual(stopped.handle(sample(0, 0), now: 0), [], "not authenticated")

        var gateway = connected()
        XCTAssertEqual(gateway.handle(sample(1, 0), now: 1), [], "the client has not advertised the feature yet")
        _ = gateway.handle(.received(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth], features: []))), now: 1)
        XCTAssertEqual(gateway.handle(sample(2, 0), now: 2), [], "an older client: never sent what it cannot decode")

        _ = gateway.handle(.received(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth]))), now: 2)
        XCTAssertEqual(gateway.clientFeatures, .supported)
        XCTAssertEqual(gateway.handle(sample(3, 100), now: 3),
                       [.send(.gatewayDemand(GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 0,
                                                                 bytesFromInternet: 100, spanMilliseconds: 0)))])
        let second = try XCTUnwrap(report(gateway.handle(sample(4, 40_100, queued: 9_000, age: 0.25), now: 4)))
        XCTAssertEqual(second.bytesFromInternet, 40_100)
        XCTAssertEqual(second.spanMilliseconds, 1_000)
        XCTAssertEqual(second.queuedBytes, 9_000)
        XCTAssertEqual(second.oldestQueuedAgeMilliseconds, 250)

        // Control drops: nothing goes out, and a reconnected link inherits nothing.
        _ = gateway.handle(.controlLost, now: 5)
        XCTAssertEqual(gateway.handle(sample(5, 80_100), now: 5), [])
        _ = gateway.handle(.controlConnected, now: 6)
        XCTAssertEqual(gateway.clientFeatures, [])
        XCTAssertEqual(gateway.handle(sample(6, 90_000), now: 6), [], "not re-authenticated")
        _ = gateway.handle(.clientAuthenticated(mac), now: 7)
        XCTAssertEqual(gateway.handle(sample(7, 95_000), now: 7), [], "features are per control link")
        _ = gateway.handle(.received(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth]))), now: 7)
        let restarted = try XCTUnwrap(report(gateway.handle(sample(8, 99_000), now: 8)))
        XCTAssertEqual(restarted.spanMilliseconds, 0, "a new series: no rate against the old link's report")

        // Another client takes over: it gets nothing of the first client's series.
        _ = gateway.handle(.clientAuthenticated(otherMac), now: 9)
        XCTAssertNil(gateway.client)
        XCTAssertEqual(gateway.handle(sample(9, 100_000), now: 9), [])
    }

    func testPingsAreAnsweredAfterAuthenticationAtMostOncePerSecond() {
        var waiting = controlUp([mac], [.bluetooth])
        XCTAssertEqual(waiting.handle(.received(.ping(ControlPing(id: 1))), now: 0), [], "not authenticated")

        var gateway = connected()
        XCTAssertEqual(gateway.handle(.received(.ping(ControlPing(id: 1))), now: 1), [.send(.pong(ControlPing(id: 1)))])
        XCTAssertEqual(gateway.handle(.received(.ping(ControlPing(id: 2))), now: 1.5), [], "too soon")
        XCTAssertEqual(gateway.handle(.received(.ping(ControlPing(id: 3))), now: 2), [.send(.pong(ControlPing(id: 3)))])
        _ = gateway.handle(.controlLost, now: 2.1)
        _ = gateway.handle(.controlConnected, now: 2.2)
        _ = gateway.handle(.clientAuthenticated(mac), now: 2.2)
        XCTAssertEqual(gateway.handle(.received(.ping(ControlPing(id: 4))), now: 2.3), [.send(.pong(ControlPing(id: 4)))],
                       "pacing is per control link")
    }

    func testClientBoundMessagesFromTheClientChangeNothing() {
        var gateway = connected()
        _ = gateway.handle(propose(1, .auto, .peerWiFi), now: 1)
        let before = gateway
        let report = GatewayDemandReport(queuedBytes: 1, oldestQueuedAgeMilliseconds: 1, bytesFromInternet: 1, spanMilliseconds: 1)
        for message: ControlMessage in [.gatewayDemand(report), .pong(ControlPing(id: 1))] {
            XCTAssertEqual(gateway.handle(.received(message), now: 2), [])
            XCTAssertEqual(gateway.status, before.status)
            XCTAssertEqual(gateway.armed, before.armed)
            XCTAssertEqual(gateway.clientFeatures, before.clientFeatures)
        }
    }
}
