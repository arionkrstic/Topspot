import Foundation
import XCTest
import TopspotCore

final class SessionMachineTests: XCTestCase {

    // MARK: Control is mandatory

    func testNoDataPathWithoutBluetoothControl() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOff), now: 0)
        let connect = machine.handle(.userConnect(phone), now: 0)
        XCTAssertFalse(connect.contains(.connectControl(phone)), "must not start without BLE")
        XCTAssertEqual(machine.status, .bluetoothUnavailable(.poweredOff))

        // A Wi-Fi link that appears on its own is refused and closed.
        XCTAssertEqual(machine.handle(.dataReady(.peerWiFi), now: 1), [.closeData(.peerWiFi)])
        XCTAssertNil(machine.active)
        XCTAssertFalse(machine.status.hasInternet)
    }

    func testBluetoothPermissionDeniedIsReported() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.unauthorized), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        XCTAssertEqual(machine.status, .permissionDenied)
    }

    func testControlStartsWhenBluetoothPowersOn() {
        var machine = makeMachine()
        _ = machine.handle(.userConnect(phone), now: 0)
        // The attempt is bounded by the connection deadline (D1.6): 30 s by default, one wake.
        XCTAssertEqual(machine.handle(.bluetoothChanged(.poweredOn), now: 1), [.connectControl(phone), .wake(at: 31)])
    }

    func testCableAloneCannotAuthorizeAProxy() {
        var machine = makeMachine(mode: .usbOnly)
        _ = machine.handle(.usbAttachment(true), now: 0)
        XCTAssertEqual(machine.handle(.dataReady(.usb), now: 0), [.closeData(.usb)])
        XCTAssertEqual(machine.status, .stopped)

        // Even with control up, a cable before authentication and agreement is refused.
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 1)
        _ = machine.handle(.userConnect(phone), now: 1)
        _ = machine.handle(.controlConnected(phone), now: 1)
        XCTAssertEqual(machine.handle(.dataReady(.usb), now: 2), [.closeData(.usb)])
        XCTAssertEqual(machine.status, .authenticating)
    }

    func testUnpairedDeviceCannotEstablishSession() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        XCTAssertEqual(machine.handle(.userConnect(stranger), now: 0), [])
        XCTAssertEqual(machine.status, .authenticationRequired)
        XCTAssertFalse(machine.isStarted)
    }

    func testAuthenticationOfAnotherPeerIsIgnored() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        XCTAssertEqual(machine.handle(.peerAuthenticated(stranger), now: 0), [])
        XCTAssertFalse(machine.authorized)
        // Messages before authentication do nothing.
        let advert = ControlMessage.capabilities(CapabilityAdvert(dataTransports: everything))
        XCTAssertEqual(machine.handle(.received(advert), now: 0), [])
    }

    func testFailedAuthenticationEndsSessionAndRequiresPairing() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        XCTAssertEqual(machine.handle(.peerAuthenticationFailed(phone), now: 0), [.disconnectControl])
        XCTAssertEqual(machine.status, .authenticationRequired)
        XCTAssertEqual(machine.handle(.tick, now: 100), [])
    }

    // MARK: Negotiation

    func testAuthenticationSendsCapabilitiesAndSettingsOverControl() {
        var machine = makeMachine(local: allWireless)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        // The handshake starts with its authentication deadline (D1.6): 10 s by default.
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 0), [.authenticate(phone), .wake(at: 10)])
        XCTAssertEqual(machine.handle(.peerAuthenticated(phone), now: 0), [
            .send(.capabilities(CapabilityAdvert(dataTransports: allWireless))),
            .send(.settings(SessionSettings(mode: .auto))),
        ])
    }

    func testControlAloneIsNotInternet() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        _ = machine.handle(.peerAuthenticated(phone), now: 0)
        XCTAssertEqual(machine.status, .controlConnected)
        XCTAssertFalse(machine.status.hasInternet)
    }

    func testAutoPrefersPeerWiFiAfterBluetoothEstablishment() {
        var machine = makeMachine()
        let effects = machine.establishControl()
        XCTAssertEqual(proposals(effects).map(\.transport), [.peerWiFi])
        XCTAssertEqual(machine.status, .controlConnected)

        let proposal = proposals(effects)[0]
        let decision = machine.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 1)
        // The path opens with its setup deadline (D1.5): 20 s for peer Wi-Fi by default.
        XCTAssertEqual(decision, [.openData(.peerWiFi), .wake(at: 21)])
        XCTAssertEqual(machine.candidateDeadline, 21)
        XCTAssertEqual(machine.status, .establishingData(.peerWiFi))
        XCTAssertFalse(machine.status.hasInternet)

        XCTAssertEqual(machine.handle(.dataReady(.peerWiFi), now: 2), [])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        XCTAssertTrue(machine.status.hasInternet)
    }

    func testDataReadyForUnagreedTransportIsRefused() {
        var machine = makeMachine()
        machine.establishControl()
        // Peer Wi-Fi was proposed; a BLE data path the gateway never accepted is closed.
        XCTAssertEqual(machine.handle(.dataReady(.bluetooth), now: 1), [.closeData(.bluetooth)])
        XCTAssertNil(machine.active)
    }

    func testStaleModeDecisionIsIgnored() {
        var machine = makeMachine()
        machine.establishControl()
        let wrongID = (machine.pendingProposal?.id ?? 0) &+ 7
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: wrongID, accepted: true))), now: 1), [])
        XCTAssertNil(machine.candidate)
    }

    func testNoCellularIsReportedOffline() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: false))), now: 3)
        XCTAssertEqual(machine.status, .offline(.noCellular))
        XCTAssertFalse(machine.status.hasInternet)
    }

    // MARK: USB is selected, never automatic

    func testChargingAloneDoesNotSelectUSB() {
        var machine = makeMachine()
        _ = machine.handle(.usbAttachment(true), now: 0)
        let effects = machine.establishControl()
        XCTAssertEqual(proposals(effects).map(\.transport), [.peerWiFi])
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.handle(.usbAttachment(false), now: 5), [])
        XCTAssertEqual(machine.handle(.usbAttachment(true), now: 6), [])
        XCTAssertEqual(machine.active, .peerWiFi)
    }

    func testExplicitUSBWorksOnlyAfterAuthorization() {
        var machine = makeMachine(mode: .usbOnly)
        _ = machine.handle(.usbAttachment(true), now: 0)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        XCTAssertNil(machine.pendingProposal, "nothing proposed before authentication")
        _ = machine.handle(.peerAuthenticated(phone), now: 0)
        let effects = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 0)
        XCTAssertEqual(proposals(effects).map(\.transport), [.usb])
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.status, .online(.usb))
    }

    func testUSBOnlyWithoutCableReportsLimitation() {
        var machine = makeMachine(mode: .usbOnly)
        let effects = machine.establishControl()
        XCTAssertTrue(proposals(effects).isEmpty)
        XCTAssertEqual(machine.status, .offline(.transportUnavailable(.cableNotAttached)))
        // Plugging in under an explicit USB choice proceeds through control.
        let attach = machine.handle(.usbAttachment(true), now: 1)
        XCTAssertEqual(proposals(attach).map(\.transport), [.usb])
    }

    func testUSBDetachInUSBOnlyGoesOfflineWithoutWirelessFallback() {
        var machine = makeMachine(mode: .usbOnly)
        _ = machine.handle(.usbAttachment(true), now: 0)
        machine.establishControl()
        machine.acceptPendingAndReady()
        let effects = machine.handle(.usbAttachment(false), now: 4)
        XCTAssertTrue(proposals(effects).isEmpty, "manual USB must not silently move to wireless")
        XCTAssertEqual(machine.status, .offline(.cableDetached))
        // An explicit return to Auto renegotiates wireless through control.
        let back = machine.handle(.userSelectMode(.auto), now: 5)
        XCTAssertEqual(proposals(back).map(\.transport), [.peerWiFi])
    }

    // MARK: Unsupported modes

    func testUnsupportedModeReportsItsLimitation() {
        var machine = makeMachine(mode: .bluetoothOnly)
        let effects = machine.establishControl(peerTransports: [.peerWiFi])
        XCTAssertTrue(proposals(effects).isEmpty)
        XCTAssertEqual(machine.status, .offline(.transportUnavailable(.notSupportedByPeer(.bluetoothOnly))))

        var local = makeMachine(mode: .bluetoothOnly, local: [.peerWiFi])
        local.establishControl()
        XCTAssertEqual(local.status, .offline(.transportUnavailable(.notSupportedLocally(.bluetoothOnly))))
    }

    func testManualModeIsNotOverriddenWhenUnavailable() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        // USB only without a cable: stop using Wi-Fi and say why, rather than keep it silently.
        let effects = machine.handle(.userSelectMode(.usbOnly), now: 3)
        XCTAssertTrue(effects.contains(.closeData(.peerWiFi)))
        XCTAssertEqual(machine.status, .offline(.transportUnavailable(.cableNotAttached)))
    }

    // MARK: Adaptive moves

    func testNegligibleDemandMigratesToBLEMakeBeforeBreak() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        let proposal = machine.handle(.policyRecommends(.bluetooth), now: 100)
        XCTAssertEqual(proposals(proposal).map(\.transport), [.bluetooth])
        XCTAssertEqual(machine.active, .peerWiFi, "old path keeps carrying data during negotiation")
        let ready = machine.acceptPendingAndReady(now: 101)
        XCTAssertEqual(ready, [.closeData(.peerWiFi)], "Topspot closes its own Wi-Fi stream only after BLE is ready")
        XCTAssertEqual(machine.status, .online(.bluetooth))
    }

    func testRenewedDemandPromotesBackToPeerWiFi() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.policyRecommends(.bluetooth), now: 100)
        machine.acceptPendingAndReady(now: 101)
        let effects = machine.handle(.policyRecommends(.peerWiFi), now: 200)
        XCTAssertEqual(proposals(effects).map(\.transport), [.peerWiFi])
        XCTAssertEqual(machine.acceptPendingAndReady(now: 201), [.closeData(.bluetooth)])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    func testPolicyCannotMoveAManualSelection() {
        var machine = makeMachine(mode: .peerWiFiOnly)
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.handle(.policyRecommends(.bluetooth), now: 100), [])
    }

    func testPeerWiFiFailureFallsBackToBLEImmediately() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        let effects = machine.handle(.dataFailed(.peerWiFi), now: 10)
        XCTAssertEqual(proposals(effects).map(\.transport), [.bluetooth])
        // The only wake is the proposal's own answer deadline (D1.6), not a retry timer.
        XCTAssertEqual(effects.filter { if case .wake = $0 { return true }; return false },
                       [.wake(at: 10 + ControlDeadlines().proposalAnswerSeconds)],
                       "fallback does not wait for a Wi-Fi retry")
        machine.acceptPendingAndReady(now: 10.2)
        XCTAssertEqual(machine.status, .online(.bluetooth))
    }

    func testFailedTransitionKeepsWorkingPath() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.policyRecommends(.bluetooth), now: 100)
        let proposal = machine.pendingProposal!
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 100)
        let effects = machine.handle(.dataFailed(.bluetooth), now: 101)
        XCTAssertFalse(effects.contains(.closeData(.peerWiFi)))
        XCTAssertEqual(machine.status, .online(.peerWiFi))

        // A rejected proposal also leaves the working path alone.
        _ = machine.handle(.policyRecommends(.bluetooth), now: 200)
        let again = machine.pendingProposal!
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: again.id, accepted: false))), now: 200), [])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    func testAllTransportsFailingIsOfflineWithBoundedRetry() {
        var machine = makeMachine(local: [.peerWiFi])
        machine.establishControl()
        machine.acceptPendingAndReady()
        let effects = machine.handle(.dataFailed(.peerWiFi), now: 10)
        XCTAssertEqual(machine.status, .offline(.dataPathFailed(.peerWiFi)))
        guard case .wake(let at)? = effects.last else { return XCTFail("expected a retry wake, got \(effects)") }
        XCTAssertGreaterThanOrEqual(at, 11)
        XCTAssertLessThanOrEqual(at, 70)
        let retry = machine.handle(.tick, now: at)
        XCTAssertEqual(proposals(retry).map(\.transport), [.peerWiFi])
    }

    // MARK: Control loss

    func testControlLossFreezesChangesAndBoundsLiveTraffic() {
        var config = SessionConfiguration()
        config.controlLossGrace = 30
        var machine = makeMachine(configuration: config)
        machine.establishControl()
        machine.acceptPendingAndReady()

        let lost = machine.handle(.controlLost, now: 50)
        // P2.2: one wake, for the earliest deadline: the recovery attempt at 51, before the grace
        // window ends at 80. The tick that starts that attempt requests the grace wake.
        XCTAssertEqual(lost.filter { if case .wake = $0 { return true }; return false }, [.wake(at: 51)])
        XCTAssertEqual(machine.nextDeadline, 51)
        XCTAssertEqual(machine.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1))
        // No unnegotiated changes while control is down.
        XCTAssertEqual(machine.handle(.userSelectMode(.bluetoothOnly), now: 51), [])
        XCTAssertEqual(machine.handle(.policyRecommends(.bluetooth), now: 51), [])
        XCTAssertEqual(machine.handle(.dataFailed(.peerWiFi), now: 52).filter { if case .send = $0 { return true }; return false }, [])
    }

    func testLiveTrafficClosesAfterGraceWithoutControl() {
        var config = SessionConfiguration()
        config.controlLossGrace = 30
        config.controlRecoveryAttempts = 100
        var machine = makeMachine(configuration: config)
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.bluetoothChanged(.poweredOff), now: 50)
        let effects = machine.handle(.tick, now: 80)
        XCTAssertTrue(effects.contains(.closeData(.peerWiFi)))
        XCTAssertEqual(machine.status, .bluetoothUnavailable(.poweredOff))
        XCTAssertFalse(machine.status.hasInternet)
    }

    func testControlRecoveryIsBoundedThenOffline() {
        var config = SessionConfiguration()
        config.controlRecoveryAttempts = 2
        config.controlLossGrace = 1000
        var machine = makeMachine(configuration: config)
        machine.establishControl()
        machine.acceptPendingAndReady()
        var effects = machine.handle(.controlLost, now: 0)
        var connects = 0
        var now: TimeInterval = 0
        for _ in 0..<10 {
            guard let wake = effects.compactMap({ e -> TimeInterval? in if case .wake(let at) = e, at < 1000 { return at }; return nil }).min() else { break }
            now = wake
            effects = machine.handle(.tick, now: now)
            if effects.contains(.connectControl(phone)) {
                connects += 1
                effects = machine.handle(.controlLost, now: now)  // the attempt fails
            }
        }
        XCTAssertEqual(connects, 2)
        XCTAssertEqual(machine.status, .offline(.controlLost))
        XCTAssertNil(machine.active)
    }

    func testControlRecoveryKeepsSessionAndAppliesModeChosenWhileDown() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        let lost = machine.handle(.controlLost, now: 10)
        guard let wake = lost.compactMap({ e -> TimeInterval? in if case .wake(let at) = e, at < 40 { return at }; return nil }).first else {
            return XCTFail("expected a recovery wake")
        }
        _ = machine.handle(.userSelectMode(.bluetoothOnly), now: 10.5)
        // The attempt starts, and the end of the grace window is now the earliest deadline (P2.2).
        XCTAssertEqual(machine.handle(.tick, now: wake), [.connectControl(phone), .wake(at: 40)])
        _ = machine.handle(.controlConnected(phone), now: wake)
        _ = machine.handle(.peerAuthenticated(phone), now: wake)
        let effects = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: wake)
        XCTAssertEqual(proposals(effects).map(\.transport), [.bluetooth])
        XCTAssertEqual(machine.active, .peerWiFi, "old path stays until the new one is agreed and ready")
    }

    // MARK: Stop and revoke

    func testUserDisconnectStopsFurtherReconnection() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.handle(.userDisconnect, now: 5), [.send(.goodbye), .closeData(.peerWiFi), .disconnectControl])
        XCTAssertEqual(machine.status, .stopped)
        XCTAssertEqual(machine.handle(.controlLost, now: 6), [])
        XCTAssertEqual(machine.handle(.bluetoothChanged(.poweredOff), now: 7), [])
        XCTAssertEqual(machine.handle(.bluetoothChanged(.poweredOn), now: 8), [])
        XCTAssertEqual(machine.handle(.tick, now: 10_000), [])
        XCTAssertEqual(machine.handle(.dataReady(.peerWiFi), now: 10_001), [.closeData(.peerWiFi)])
    }

    func testRevocationEndsSessionAndBlocksReconnect() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        let effects = machine.handle(.peerRevoked(phone), now: 5)
        XCTAssertEqual(effects, [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertEqual(machine.status, .authenticationRequired)
        XCTAssertEqual(machine.handle(.userConnect(phone), now: 6), [])
    }

    func testGatewayGoodbyeIsReportedAndNotRetried() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.received(.goodbye), now: 5)
        XCTAssertEqual(machine.status, .offline(.gatewayStopped))
        XCTAssertEqual(machine.handle(.tick, now: 500), [])
    }

    // MARK: Optional control features (D16)

    func testPeerFeaturesComeFromTheAuthenticatedAdvertAndEndWithTheSession() {
        var machine = makeMachine()
        machine.establishControl()
        XCTAssertEqual(machine.peerFeatures, ControlFeatures.supported)
        XCTAssertTrue(machine.peerMessagesAccepted)

        // An older gateway's advert has no features: it supports none of the additions.
        _ = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything, features: []))), now: 1)
        XCTAssertEqual(machine.peerFeatures, ControlFeatures())

        _ = machine.handle(.controlLost, now: 2)
        XCTAssertFalse(machine.peerMessagesAccepted, "nothing received counts while control is recovered")
        _ = machine.handle(.userDisconnect, now: 3)
        XCTAssertNil(machine.peerFeatures)
    }

    func testDemandMessagesLeaveTheSessionUnchanged() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        let report = GatewayDemandReport(queuedBytes: 70_000, oldestQueuedAgeMilliseconds: 900,
                                         bytesFromInternet: 1 << 40, spanMilliseconds: 1_000)
        let messages: [ControlMessage] = [.gatewayDemand(report), .ping(ControlPing(id: 1)), .pong(ControlPing(id: 1))]
        for message in messages {
            var copy = machine
            XCTAssertEqual(copy.handle(.received(message), now: 5), [], "\(message)")
            XCTAssertEqual(copy.status, machine.status)
            XCTAssertEqual(copy.active, machine.active)
            XCTAssertEqual(copy.pendingProposal, machine.pendingProposal)
        }
    }
}
