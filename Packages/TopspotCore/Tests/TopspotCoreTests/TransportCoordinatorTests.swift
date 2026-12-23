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

    func testHardBLEFailureAfterAFailedPromotionFallsBackAtOnce() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.failingLinks = [.peerWiFi]
        rig.demand(1_000, queued: 100_000, at: 2)
        rig.advance(to: 2.5)
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1)
        rig.failingLinks = []

        // Minutes later the working BLE path fails hard while peer Wi-Fi would work.
        rig.advance(to: 200)
        rig.failLink(.bluetooth)
        // Fixed 2026-12-19: SessionMachine.dataFailed used to keep `failedInMode` from the
        // failed promotion at 2.5, so this BLE failure skipped peer Wi-Fi and waited for the
        // data retry timer. Link loss now falls back at once, as D03 requires.
        XCTAssertEqual(proposals(rig.clientEffects(at: 200)).map(\.transport), [.peerWiFi])
        rig.advance(to: 201.5)
        XCTAssertEqual(rig.proposalLog(after: 2), [RigProposal(time: 200, transport: .peerWiFi)])
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 1, "a working link failing is not a failed promotion")
    }

    func testReboundWiFiRequiresNewLowDemandBeforeDemotion() {
        let rig = CoordinatorRig(local: [.peerWiFi])
        rig.start()
        rig.replay(from: 1, through: 55) { _ in RigLoad(0) }
        XCTAssertEqual(rig.coordinator.policy.demotionDueAt, 61)

        rig.failLink(.peerWiFi) // No fallback available; the same transport retries.
        XCTAssertNil(rig.active)
        rig.demand(0, at: 55.25)
        XCTAssertNil(rig.coordinator.policy.demotionDueAt, "no demotion timer without a data path")

        rig.advance(to: 57)
        XCTAssertEqual(rig.active, .peerWiFi)
        XCTAssertEqual(rig.coordinator.activationCount, 2)
        rig.user(.localTransportsChanged(allWireless))
        rig.replay(from: 57, through: 116) { _ in RigLoad(0) }
        XCTAssertEqual(rig.proposalLog(after: 57), [], "the previous path's idle time cannot shorten this one's")
        XCTAssertEqual(rig.coordinator.policy.demotionDueAt, 117)
        XCTAssertEqual(proposals(rig.demand(0, at: 117)).map(\.transport), [.bluetooth])
    }

    func testReboundBLERequiresNewSustainedDemandBeforePromotion() {
        let rig = CoordinatorRig(local: [.bluetooth])
        rig.start()
        rig.replay(from: 1, through: 2) { _ in RigLoad(50_000) }

        rig.failLink(.bluetooth)
        XCTAssertNil(rig.active)
        rig.demand(50_000, at: 2.25)
        rig.advance(to: 4)
        XCTAssertEqual(rig.active, .bluetooth)
        XCTAssertEqual(rig.coordinator.activationCount, 2)
        rig.user(.localTransportsChanged(allWireless))
        rig.replay(from: 4, through: 6) { _ in RigLoad(50_000) }
        XCTAssertEqual(rig.proposalLog(after: 3.5), [], "the old link and the unbound interval are not new demand")
        XCTAssertEqual(proposals(rig.demand(50_000, at: 7)).map(\.transport), [.peerWiFi])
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

    // MARK: - Gateway demand and BLE control round trips (D16)

    private func pingsIn(_ effects: [SessionEffect]) -> [ControlPing] {
        effects.compactMap { effect in
            if case .send(.ping(let ping)) = effect { return ping }
            return nil
        }
    }

    private func steady(_ time: TimeInterval, upPerSecond: UInt64 = 1_000) -> DemandReading {
        DemandReading(time: time, bytesFromApps: UInt64(time) * upPerSecond, bytesForApps: 0)
    }

    func testRecordObservesWhatTheMeterMeasures() throws {
        var recorded = coordinatorOnBluetoothInAuto(gatewayFeatures: [])
        var observed = recorded
        var meter = DemandMeter()
        for second in 0...8 {
            let reading = DemandReading(time: Double(second), bytesFromApps: UInt64(second) * 50_000, bytesForApps: 0)
            let step = recorded.record(reading)
            XCTAssertEqual(step.measurement, meter.record(reading), "t=\(second)")
            let expected = step.measurement.map { observed.observe($0.sample) } ?? []
            XCTAssertEqual(step.effects, expected, "t=\(second)")
            XCTAssertEqual(recorded.lastRecommendation, observed.lastRecommendation, "t=\(second)")
        }
        XCTAssertEqual(recorded.lastRecommendation, .promote(.sustainedDemand))
    }

    func testSamplingGapCannotStandInForSustainedDemand() {
        var c = coordinatorOnBluetoothInAuto(gatewayFeatures: [])
        for t in 0...2 { XCTAssertTrue(c.record(steady(Double(t), upPerSecond: 50_000)).effects.isEmpty) }
        XCTAssertNil(c.record(steady(100, upPerSecond: 50_000)).measurement)
        for t in 101...103 {
            XCTAssertTrue(c.record(steady(Double(t), upPerSecond: 50_000)).effects.isEmpty, "t=\(t)")
        }
        XCTAssertEqual(proposals(c.record(steady(104, upPerSecond: 50_000)).effects).map(\.transport), [.peerWiFi])
    }

    func testSamplingGapRestartsLowDemandWindowWithoutResettingDwell() {
        let rig = CoordinatorRig()
        rig.start()
        rig.advance(to: 1)
        var c = rig.coordinator
        for t in 1...3 { _ = c.record(steady(Double(t), upPerSecond: 0)) }
        XCTAssertNotNil(c.policy.demotionDueAt)
        XCTAssertNil(c.record(steady(100, upPerSecond: 0)).measurement)
        XCTAssertNil(c.policy.demotionDueAt)
        for t in 101...160 { XCTAssertTrue(c.record(steady(Double(t), upPerSecond: 0)).effects.isEmpty, "t=\(t)") }
        XCTAssertEqual(proposals(c.record(steady(161, upPerSecond: 0)).effects).map(\.transport), [.bluetooth])
    }

    func testResetDemandDoesNotJoinWindowsFromSeparateSamplingRuns() {
        var c = coordinatorOnBluetoothInAuto(gatewayFeatures: [])
        for t in 0...2 { _ = c.record(steady(Double(t), upPerSecond: 50_000)) }
        c.resetDemand()
        XCTAssertNil(c.record(steady(3, upPerSecond: 50_000)).measurement)
        for t in 4...6 { XCTAssertTrue(c.record(steady(Double(t), upPerSecond: 50_000)).effects.isEmpty) }
        XCTAssertEqual(proposals(c.record(steady(7, upPerSecond: 50_000)).effects).map(\.transport), [.peerWiFi])
    }

    func testPingsOnlyInAutoWhileBLECarriesFlowingDataToAGatewayThatAnswers() {
        // Probed: Auto on BLE, data flowing, the gateway answers pings. One every 5 s.
        var coordinator = coordinatorOnBluetoothInAuto()
        var sentAt: [TimeInterval] = []
        for second in 1...12 {
            if !pingsIn(coordinator.record(steady(Double(second))).effects).isEmpty { sentAt.append(Double(second)) }
        }
        XCTAssertEqual(sentAt, [2, 7, 12], "no answer: each times out and the next is due 5 s on")

        // An older gateway that never advertised pings.
        var older = coordinatorOnBluetoothInAuto(gatewayFeatures: [.gatewayDemand])
        // Nothing flowing.
        var idle = coordinatorOnBluetoothInAuto()
        // A manual mode.
        var manual = coordinatorOnBluetoothInAuto()
        _ = manual.handle(.userSelectMode(.bluetoothOnly), now: 0)
        for second in 1...12 {
            XCTAssertTrue(pingsIn(older.record(steady(Double(second))).effects).isEmpty)
            XCTAssertTrue(pingsIn(idle.record(steady(Double(second), upPerSecond: 0)).effects).isEmpty)
            XCTAssertTrue(pingsIn(manual.record(steady(Double(second))).effects).isEmpty)
        }

        // Peer Wi-Fi carries data: BLE control round trips say nothing about its latency.
        let rig = CoordinatorRig()
        rig.start()
        rig.advance(to: 1)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        rig.gatewaySample(GatewayDemandReading(time: 1, bytesFromInternet: 0))
        for second in 1...12 { rig.record(steady(Double(second), upPerSecond: 50_000)) }
        XCTAssertEqual(rig.coordinator.probe.pingsSent, 0)
        XCTAssertEqual(rig.coordinator.meter.gatewayReports, 1, "reports still arrive on peer Wi-Fi")
    }

    func testTimedOutPingCountsAsInteractiveDelayOnBLE() throws {
        var coordinator = coordinatorOnBluetoothInAuto()
        for second in 1...6 { _ = coordinator.record(steady(Double(second))) }
        XCTAssertTrue(coordinator.probe.awaitingAnswer, "the ping sent at 2 was never answered")
        let step = coordinator.record(steady(7))
        let measurement = try XCTUnwrap(step.measurement)
        XCTAssertEqual(try XCTUnwrap(measurement.sample.interactiveLatency), 5, accuracy: 1e-9)
        XCTAssertEqual(coordinator.lastRecommendation, .promote(.interactiveLatency))
        XCTAssertEqual(proposals(step.effects).map(\.transport), [.peerWiFi])
        XCTAssertEqual(pingsIn(step.effects).count, 1, "and the next probe goes out")
        XCTAssertEqual(coordinator.probe.timedOut, 1)
    }

    func testRoundTripIsNotInteractiveLatencyOnceBLEStopsCarryingData() throws {
        var coordinator = coordinatorOnBluetoothInAuto()
        _ = coordinator.record(steady(1))
        let ping = try XCTUnwrap(pingsIn(coordinator.record(steady(2)).effects).first)
        // Peer Wi-Fi takes over before the answer arrives.
        let proposal = try XCTUnwrap(proposals(coordinator.handle(.policyRecommends(.peerWiFi), now: 2.1)).first)
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 2.2)
        _ = coordinator.handle(.dataReady(.peerWiFi), now: 2.3)
        _ = coordinator.handle(.received(.pong(ping)), now: 2.9)
        XCTAssertEqual(try XCTUnwrap(coordinator.lastControlRoundTrip), 0.9, accuracy: 1e-9)
        let measurement = try XCTUnwrap(coordinator.record(steady(3)).measurement)
        XCTAssertNil(measurement.sample.interactiveLatency)
    }

    func testBLERebindDoesNotPromoteOnDelayFromTheRetiredBLEPath() throws {
        // The same control link survives a short Wi-Fi handoff and fallback to a new
        // BLE data path. Answers (and timeout) still measure control, not the new data path.
        for answerAt: Double? in [2.6, 2.95, nil] {
            var c = coordinatorOnBluetoothInAuto()
            _ = c.record(steady(1))
            let ping = try XCTUnwrap(pingsIn(c.record(steady(2)).effects).first)
            if answerAt == 2.6 { _ = c.handle(.received(.pong(ping)), now: 2.6) }
            let up = try XCTUnwrap(proposals(c.observe(DemandSample(
                time: 2.65, offeredBytesPerSecond: 0, queuedBytes: 100_000))).first)
            XCTAssertEqual(up.transport, .peerWiFi)
            _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: up.id, accepted: true))), now: 2.7)
            _ = c.handle(.dataReady(.peerWiFi), now: 2.75)
            let down = try XCTUnwrap(proposals(c.handle(.dataFailed(.peerWiFi), now: 2.8)).first)
            XCTAssertEqual(down.transport, .bluetooth)
            _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: down.id, accepted: true))), now: 2.85)
            _ = c.handle(.dataReady(.bluetooth), now: 2.9)
            if answerAt == 2.95 { _ = c.handle(.received(.pong(ping)), now: 2.95) }

            let step = c.record(steady(answerAt == nil ? 7 : 3))
            XCTAssertEqual(try XCTUnwrap(c.lastControlRoundTrip), (answerAt ?? 7) - 2, accuracy: 1e-9)
            XCTAssertNil(try XCTUnwrap(step.measurement).sample.interactiveLatency)
            XCTAssertEqual(c.lastRecommendation, .stay)
            XCTAssertTrue(proposals(step.effects).isEmpty)

            // A probe entirely on the new BLE path still promotes on real delay.
            let freshPing = try XCTUnwrap(pingsIn(step.effects).first
                                          ?? pingsIn(c.record(steady(7)).effects).first)
            _ = c.handle(.received(.pong(freshPing)), now: 7.7)
            let fresh = c.record(steady(8))
            XCTAssertEqual(try XCTUnwrap(fresh.measurement?.sample.interactiveLatency), 0.7, accuracy: 1e-9)
            XCTAssertEqual(proposals(fresh.effects).map(\.transport), [.peerWiFi])
        }
    }

    func testDemandInputCountsOnlyWhileThePeerIsAuthenticated() throws {
        let report = GatewayDemandReport(queuedBytes: 90_000, oldestQueuedAgeMilliseconds: 900,
                                         bytesFromInternet: 1_000, spanMilliseconds: 0)
        // Before authentication.
        var early = TransportCoordinator(machine: makeMachine(), random: FixedRandom(value: 0.5))
        early.bringUpControl()
        XCTAssertEqual(early.handle(.received(.gatewayDemand(report)), now: 0), [])
        XCTAssertEqual(early.meter.gatewayReports, 0)

        var coordinator = coordinatorOnBluetoothInAuto()
        _ = coordinator.record(steady(1))
        let ping = try XCTUnwrap(pingsIn(coordinator.record(steady(2)).effects).first)
        _ = coordinator.handle(.received(.gatewayDemand(report)), now: 2.1)
        XCTAssertEqual(coordinator.meter.gatewayReports, 1)

        // Control drops: the report and the outstanding ping go with it.
        _ = coordinator.handle(.controlLost, now: 2.2)
        XCTAssertFalse(coordinator.probe.awaitingAnswer)
        _ = coordinator.handle(.received(.pong(ping)), now: 2.3)
        _ = coordinator.handle(.received(.gatewayDemand(report)), now: 2.3)
        XCTAssertNil(coordinator.lastControlRoundTrip)
        XCTAssertEqual(coordinator.meter.gatewayReports, 1)
        let during = try XCTUnwrap(coordinator.record(steady(3)).measurement)
        XCTAssertFalse(during.includesGatewayReport, "the earlier report was forgotten with the control link")

        // Reconnected but not yet authenticated: still nothing counts.
        _ = coordinator.handle(.controlConnected(phone), now: 3.5)
        _ = coordinator.handle(.received(.gatewayDemand(report)), now: 3.6)
        XCTAssertEqual(coordinator.meter.gatewayReports, 1)
        _ = coordinator.handle(.peerAuthenticated(phone), now: 3.7)
        _ = coordinator.handle(.received(.pong(ping)), now: 3.8)
        XCTAssertNil(coordinator.lastControlRoundTrip, "an answer from the old link matches nothing")
        _ = coordinator.handle(.received(.gatewayDemand(report)), now: 3.9)
        XCTAssertEqual(coordinator.meter.gatewayReports, 2)
    }
}
