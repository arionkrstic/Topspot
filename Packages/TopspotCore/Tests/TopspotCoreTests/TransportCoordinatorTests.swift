import Foundation
import XCTest
import TopspotCore

/// Contract tests for `TransportCoordinator`: what it forwards, what it holds back and what
/// it reports to the policy. Uses `CoordinatorRig` (WorkloadReplayTests.swift): a real
/// session machine, policy and gateway with a fake clock.
final class TransportCoordinatorTests: XCTestCase {

    func testOtherEventsPassThroughUnchanged() {
        let rig = CoordinatorRig()
        rig.start()
        rig.advance(to: 1)
        var coordinator = rig.coordinator
        var reference = rig.coordinator.machine
        let events: [SessionEvent] = [
            .received(.gatewayStatus(GatewayStatus(cellularAvailable: false))),
            .tick,
            .usbAttachment(true),
            .localTransportsChanged(everything),
            .controlLost,
            .tick,
            .controlConnected(phone),
            .peerAuthenticated(phone),
            .userSelectMode(.bluetoothOnly),
            .userDisconnect,
        ]
        for (index, event) in events.enumerated() {
            let now = 2 + Double(index)
            XCTAssertEqual(coordinator.handle(event, now: now), reference.handle(event, now: now), "\(event)")
            XCTAssertEqual(coordinator.status, reference.status, "\(event)")
        }
        XCTAssertEqual(coordinator.status, .stopped)
    }

    func testDisconnectReturnsTheMachineEffects() {
        let rig = CoordinatorRig()
        rig.start()
        rig.advance(to: 1)
        var coordinator = rig.coordinator
        XCTAssertEqual(coordinator.handle(.userDisconnect, now: 2),
                       [.send(.goodbye), .closeData(.peerWiFi), .disconnectControl])
    }

    func testActivationIsReportedWhenThePathIsReady() {
        let rig = CoordinatorRig()
        rig.start()
        XCTAssertEqual(rig.coordinator.activationCount, 0, "a proposal or candidate is not an activation")
        rig.advance(to: 0.5)
        XCTAssertEqual(rig.coordinator.activationCount, 1)
    }

    func testInitialPeerWiFiBringUpFailureFallsBackAndBacksOff() {
        let rig = CoordinatorRig()
        rig.failingLinks = [.peerWiFi]
        rig.start()
        rig.advance(to: 1)
        XCTAssertEqual(rig.status, .online(.bluetooth))
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1)
        XCTAssertEqual(rig.coordinator.policy.promotionRetryNotBefore, 1.5, "failed at 0.5, first delay 1 s")

        rig.failingLinks = []
        XCTAssertEqual(rig.demand(1_000, queued: 100_000, at: 1), [], "still backing off")
        XCTAssertEqual(proposals(rig.demand(1_000, queued: 100_000, at: 1.5)).map(\.transport), [.peerWiFi])
        rig.advance(to: 2)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.proposalLog(after: -1), [RigProposal(time: 0, transport: .peerWiFi),
                                                    RigProposal(time: 0.5, transport: .bluetooth),
                                                    RigProposal(time: 1.5, transport: .peerWiFi)])
        XCTAssertEqual(rig.coordinator.policy.promotionRetryNotBefore, -Double.infinity, "success clears the backoff")
    }

    func testRejectedPromotionBacksOffAndFollowsThePhonesAdvert() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        // The phone loses peer Wi-Fi; its new advert is still in flight when the Mac proposes.
        rig.advance(to: 1.5)
        rig.holdGatewayAdverts = true
        rig.phoneEvent(.localTransportsChanged([.bluetooth, .usb]))

        rig.demand(1_000, queued: 100_000, at: 2)
        XCTAssertEqual(rig.proposalLog(after: 1), [RigProposal(time: 2, transport: .peerWiFi)])
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1, "the phone refused over BLE control")
        XCTAssertEqual(rig.coordinator.policy.promotionRetryNotBefore, 3)
        XCTAssertEqual(rig.status, .online(.bluetooth), "the working path is kept")

        rig.advance(to: 2.5)
        rig.holdGatewayAdverts = false
        rig.releaseGatewayAdverts()
        rig.replay(from: 3, through: 9) { _ in RigLoad(1_000, queued: 100_000) }
        XCTAssertEqual(rig.proposalLog(after: 2), [], "peer Wi-Fi is not offered, so it is not proposed")

        rig.advance(to: 9.5)
        rig.phoneEvent(.localTransportsChanged(everything))
        rig.demand(1_000, queued: 100_000, at: 10)
        rig.advance(to: 10.5)
        XCTAssertEqual(rig.proposalLog(after: 2), [RigProposal(time: 10, transport: .peerWiFi)])
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.clientEffects(at: 10.5), [.closeData(.bluetooth)])
    }

    func testControlLossDuringPromotionIsNotAFailedPromotion() {
        let rig = CoordinatorRig.onBluetoothInAuto(linkSetup: 2)  // BLE ready at 2, Auto at 2.5
        rig.demand(1_000, queued: 100_000, at: 3)
        XCTAssertEqual(rig.coordinator.machine.candidate, .peerWiFi)

        rig.advance(to: 4)
        rig.loseControl()
        XCTAssertTrue(rig.clientEffects(at: 4).contains(.closeData(.peerWiFi)), "an unfinished path closes")
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 0)
        XCTAssertEqual(rig.coordinator.policy.promotionRetryNotBefore, -Double.infinity)
        XCTAssertEqual(rig.status, .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1))
        XCTAssertEqual(rig.demand(1_000, queued: 100_000, at: 4.5), [], "frozen while control is down")
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.queueBacklog))

        // Recovery succeeds at 5; the next sample promotes again without a backoff.
        rig.demand(1_000, queued: 100_000, at: 5)
        XCTAssertEqual(rig.proposalLog(after: 2.5), [RigProposal(time: 3, transport: .peerWiFi),
                                                     RigProposal(time: 5, transport: .peerWiFi)])
        rig.advance(to: 7)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
    }

    func testControlLossOnBLEFreezesPromotionUntilRecovered() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.advance(to: 2)
        rig.controlReachable = false
        rig.loseControl()
        // Recovery attempts at 3, 4.5, 7.5 and 13.5 fail; the one at 25.5 succeeds.
        for second in 3...25 {
            if second == 20 { rig.controlReachable = true }
            XCTAssertEqual(rig.demand(1_000, queued: 100_000, at: Double(second)), [], "t=\(second)")
            if second == 10 {
                XCTAssertEqual(rig.status, .controlRecovering(dataStillFlowing: .bluetooth, attempt: 4))
            }
        }
        XCTAssertEqual(rig.proposalLog(after: 1), [])
        rig.demand(1_000, queued: 100_000, at: 26)
        XCTAssertEqual(rig.proposalLog(after: 1), [RigProposal(time: 26, transport: .peerWiFi)])
    }

    func testModeChangeDuringPromotionIsNotAFailedPromotion() {
        let rig = CoordinatorRig.onBluetoothInAuto(linkSetup: 2)
        rig.demand(1_000, queued: 100_000, at: 3)
        rig.advance(to: 4)
        rig.user(.userSelectMode(.bluetoothOnly))
        XCTAssertTrue(rig.clientEffects(at: 4).contains(.closeData(.peerWiFi)))
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 0)
        rig.replay(from: 5, through: 30) { _ in RigLoad(1_000, queued: 100_000) }
        XCTAssertEqual(rig.proposalLog(after: 3), [])
        XCTAssertEqual(rig.status, .online(.bluetooth))
    }

    func testManualPeerWiFiFailuresAreNotPolicyPromotions() {
        let rig = CoordinatorRig(mode: .peerWiFiOnly)
        rig.failingLinks = [.peerWiFi]
        rig.start()
        rig.advance(to: 1)
        XCTAssertEqual(rig.status, .offline(.dataPathFailed(.peerWiFi)))
        rig.advance(to: 120)
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 0)
        let proposed = rig.proposalLog(after: -1)
        XCTAssertGreaterThan(proposed.count, 1, "the machine's own bounded retry runs")
        XCTAssertEqual(Set(proposed.map(\.transport)), [.peerWiFi], "a manual selection never falls back to BLE")
    }

    func testHardBLEFailureAfterAFailedPromotionIsDelayed() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.failingLinks = [.peerWiFi]
        rig.demand(1_000, queued: 100_000, at: 2)
        rig.advance(to: 2.5)
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1)
        rig.failingLinks = []

        // Minutes later the working BLE path fails hard while peer Wi-Fi would work.
        rig.advance(to: 200)
        rig.failLink(.bluetooth)
        // BUG: SessionMachine.dataFailed keeps `failedInMode` from the failed promotion at 2.5
        // (it is cleared only by dataReady), so when the active BLE path fails it excludes peer
        // Wi-Fi, goes offline and waits for the data retry timer instead of falling back at
        // once. D03 says link loss overrides dwell and fallback is immediate; peer Wi-Fi retry
        // pacing belongs to the policy's promotion backoff. Minimal fix: in the active-path
        // branch of `dataFailed`, set `failedInMode = [kind]` before `proposeBest()`. With the
        // fix, the effects at 200 contain a peer Wi-Fi proposal and these assertions flip.
        XCTAssertEqual(proposals(rig.clientEffects(at: 200)), [])
        XCTAssertEqual(rig.clientEffects(at: 200), [.wake(at: 201)])
        XCTAssertEqual(rig.status, .offline(.dataPathFailed(.bluetooth)))
        rig.advance(to: 201.5)
        XCTAssertEqual(rig.proposalLog(after: 2), [RigProposal(time: 201, transport: .peerWiFi)])
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1, "a working link failing is not a failed promotion")
    }

    func testPolicyNeverRecommendsUSB() {
        // USB only is manual: the coordinator holds the policy's view on USB at `.stay` and
        // forwards nothing, even when the cable is the active path and demand swings.
        let rig = CoordinatorRig(mode: .usbOnly)
        rig.setCable(true)
        rig.start()
        rig.replay(from: 1, through: 200) { t in
            Int(t) % 3 == 0 ? RigLoad(500_000, queued: 500_000) : RigLoad(0)
        }
        XCTAssertEqual(rig.coordinator.lastRecommendation, .stay)
        XCTAssertEqual(rig.proposalLog(after: 0), [])
        XCTAssertEqual(rig.status, .online(.usb))
    }
}
