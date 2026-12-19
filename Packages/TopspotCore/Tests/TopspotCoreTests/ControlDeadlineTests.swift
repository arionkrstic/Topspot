import Foundation
import XCTest
import TopspotCore

// MARK: - Control-plane deadlines (D1.6)
//
// Two waits on the peer over BLE control had no bound. A peripheral that accepted the BLE
// connection but never answered handshake message 1 (or a central that connected to the iPhone
// and never finished the handshake) held that end indefinitely, and a proposal the gateway never
// answered stayed pending forever and blocked every later proposal. Now each wait ends at its
// deadline: an unauthenticated link is dropped as a control loss (bounded recovery, grace from
// the first loss), and an unanswered proposal is dropped and handled like a rejection. Logic
// only; no radio.

private func wakes(_ effects: [SessionEffect]) -> [TimeInterval] {
    effects.compactMap { effect in
        if case .wake(let at) = effect { return at }
        return nil
    }
}

final class ControlDeadlineTests: XCTestCase {
    private let mac = PeerID("mac-A")

    // MARK: Configuration

    func testDefaultsAreTenSecondsAndBounded() {
        let deadlines = ControlDeadlines()
        XCTAssertEqual(deadlines.authenticationSeconds, 10)
        XCTAssertEqual(deadlines.proposalAnswerSeconds, 10)
        XCTAssertEqual(SessionConfiguration().controlDeadlines, deadlines)
        XCTAssertEqual(GatewayMachine(pairedClients: [], localTransports: []).controlDeadlines, deadlines)

        let odd = ControlDeadlines(authentication: .infinity, proposalAnswer: -5)
        XCTAssertEqual(odd.authenticationSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(odd.proposalAnswerSeconds, ControlDeadlines.minimum)
        XCTAssertEqual(ControlDeadlines(authentication: .nan).authenticationSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(ControlDeadlines(proposalAnswer: 10_000).proposalAnswerSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(ControlDeadlines(authentication: 0).authenticationSeconds, ControlDeadlines.minimum)
    }

    func testEachDeadlineUsesItsConfiguredValue() {
        var configuration = SessionConfiguration()
        configuration.controlDeadlines = ControlDeadlines(authentication: 2, proposalAnswer: 3)
        var machine = makeMachine(configuration: configuration)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 1)
        _ = machine.handle(.userConnect(phone), now: 1)
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 1), [.authenticate(phone), .wake(at: 3)])
        _ = machine.handle(.peerAuthenticated(phone), now: 1)
        let advert = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 1)
        XCTAssertEqual(wakes(advert), [4])
        XCTAssertEqual(machine.proposalDeadline, 4)

        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything,
                                     controlDeadlines: ControlDeadlines(authentication: 3))
        _ = gateway.handle(.userStart, now: 0)
        XCTAssertEqual(gateway.handle(.controlConnected, now: 1), [.wake(at: 4)])
    }

    // MARK: Mac: authentication

    /// The defect: the peripheral accepts the BLE connection and never answers handshake message
    /// 1. At the deadline the Mac drops the link and recovers within its bounded budget; the
    /// adapter can tell this loss apart to skip that peripheral when it rediscovers.
    func testPeripheralThatNeverAnswersTheHandshakeIsDroppedAtItsDeadline() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 0), [.authenticate(phone), .wake(at: 10)])
        XCTAssertEqual(machine.authenticationDeadline, 10)
        XCTAssertEqual(machine.handle(.tick, now: 9.9), [])
        XCTAssertEqual(machine.status, .authenticating)

        XCTAssertEqual(machine.handle(.tick, now: 10), [.disconnectControl, .wake(at: 11)], "dropped, recovery at once")
        XCTAssertFalse(machine.controlUp)
        XCTAssertNil(machine.authenticationDeadline)
        XCTAssertEqual(machine.authenticationTimeouts, 1)
        XCTAssertEqual(machine.lastControlTimeout, .authentication)
        XCTAssertEqual(machine.status, .connectingControl)

        // The next attempt reaches the right iPhone: it authenticates in time and nothing expires.
        // The attempt itself is bounded by its connection deadline at 41 (D1.6).
        XCTAssertEqual(machine.handle(.tick, now: 11), [.connectControl(phone), .wake(at: 41)])
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 11), [.authenticate(phone), .wake(at: 21)])
        _ = machine.handle(.peerAuthenticated(phone), now: 12)
        XCTAssertNil(machine.authenticationDeadline)
        XCTAssertEqual(machine.handle(.tick, now: 21), [])
        XCTAssertEqual(machine.authenticationTimeouts, 1)
        XCTAssertEqual(machine.status, .controlConnected)
    }

    /// Authentication of another peer is ignored, so it cannot stop the deadline either.
    func testAnotherPeersAuthenticationDoesNotStopTheDeadline() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        XCTAssertEqual(machine.handle(.peerAuthenticated(stranger), now: 1), [])
        XCTAssertEqual(machine.handle(.tick, now: 10).first, .disconnectControl)
        XCTAssertEqual(machine.authenticationTimeouts, 1)
    }

    /// Each missed deadline is one recovery attempt (D19): a peripheral that always connects and
    /// never authenticates cannot keep the Mac retrying without limit.
    func testAuthenticationTimeoutsCountAgainstTheRecoveryBudget() {
        var configuration = SessionConfiguration()
        configuration.controlRecoveryAttempts = 3
        var machine = makeMachine(configuration: configuration)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        var effects = machine.handle(.userConnect(phone), now: 0)
        var now: TimeInterval = 0
        var connects = 0
        for _ in 0..<20 {
            if effects.contains(.connectControl(phone)) {
                connects += 1
                effects = machine.handle(.controlConnected(phone), now: now)  // connects, never authenticates
            }
            guard let wake = wakes(effects).min() else { break }
            now = wake
            effects = machine.handle(.tick, now: now)
        }
        XCTAssertEqual(connects, 1 + 3, "the first connection and three recovery attempts")
        XCTAssertEqual(machine.authenticationTimeouts, 4)
        XCTAssertEqual(machine.status, .offline(.controlLost))
        XCTAssertEqual(machine.handle(.tick, now: now + 1_000), [])
    }

    /// Live data keeps the grace window from the first loss through reconnections that time out.
    /// P2.2: each step requests one wake, for the earliest deadline; the grace window's end at 40
    /// is requested whenever it becomes the earliest, so it is never missed.
    func testGraceRunsFromTheFirstLossThroughAuthenticationTimeouts() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.active, .peerWiFi)
        XCTAssertEqual(machine.handle(.controlLost, now: 10), [.wake(at: 11)], "recovery first; grace ends at 40")
        XCTAssertEqual(machine.handle(.tick, now: 11), [.connectControl(phone), .wake(at: 40)])
        _ = machine.handle(.controlConnected(phone), now: 11)
        XCTAssertEqual(machine.handle(.tick, now: 21), [.disconnectControl, .wake(at: 22.5)])
        XCTAssertEqual(machine.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 2))

        XCTAssertEqual(machine.handle(.tick, now: 22.5), [.connectControl(phone), .wake(at: 40)])
        _ = machine.handle(.controlConnected(phone), now: 22.5)
        XCTAssertEqual(machine.handle(.tick, now: 32.5).first, .disconnectControl)
        XCTAssertEqual(machine.handle(.tick, now: 35.5), [.connectControl(phone), .wake(at: 40)])
        // The authentication deadline at 45.5 is later than the wake already requested for 40.
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 35.5), [.authenticate(phone)])
        XCTAssertEqual(machine.handle(.tick, now: 40), [.closeData(.peerWiFi), .wake(at: 45.5)],
                       "grace from the first loss at 10; the authentication deadline is next")
        XCTAssertNil(machine.active)
        XCTAssertFalse(machine.status.hasInternet)
        XCTAssertEqual(machine.authenticationTimeouts, 2)
    }

    func testLossOrAuthenticationEndsTheDeadline() {
        var lost = makeMachine()
        _ = lost.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = lost.handle(.userConnect(phone), now: 0)
        _ = lost.handle(.controlConnected(phone), now: 0)
        _ = lost.handle(.controlLost, now: 5)
        XCTAssertNil(lost.authenticationDeadline)
        XCTAssertFalse(lost.handle(.tick, now: 10).contains(.disconnectControl))
        XCTAssertEqual(lost.authenticationTimeouts, 0)

        var stopped = makeMachine()
        _ = stopped.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = stopped.handle(.userConnect(phone), now: 0)
        _ = stopped.handle(.controlConnected(phone), now: 0)
        _ = stopped.handle(.userDisconnect, now: 5)
        XCTAssertEqual(stopped.handle(.tick, now: 10), [])
        XCTAssertEqual(stopped.authenticationTimeouts, 0)
    }

    // MARK: Mac: proposals

    /// The defect: a decision is lost, so the proposal stays pending and blocks every later one.
    /// In Auto the unanswered peer Wi-Fi proposal falls back to BLE at its deadline, through BLE
    /// control again, and the late decision for the old proposal is ignored.
    func testUnansweredProposalInAutoFallsBackAndALateDecisionIsIgnored() {
        var machine = makeMachine()
        let first = machine.establishControl()
        let wifi = proposals(first)[0]
        XCTAssertEqual(wifi.transport, .peerWiFi)
        XCTAssertEqual(wakes(first), [10])
        XCTAssertEqual(machine.proposalDeadline, 10)

        // While it is pending, nothing else is proposed.
        XCTAssertEqual(machine.handle(.policyRecommends(.bluetooth), now: 5), [])
        XCTAssertEqual(machine.handle(.tick, now: 9.9), [])
        XCTAssertEqual(machine.pendingProposal, wifi)

        let expired = machine.handle(.tick, now: 10)
        let fallback = ModeProposal(id: wifi.id &+ 1, mode: .auto, transport: .bluetooth)
        XCTAssertEqual(expired, [.send(.proposeMode(fallback)), .wake(at: 20)])
        XCTAssertEqual(machine.proposalTimeouts, 1)
        XCTAssertEqual(machine.lastProposalTimeout, .peerWiFi)
        XCTAssertEqual(machine.lastControlTimeout, .proposalAnswer)

        // The lost decision turns up after all: it matches nothing and opens nothing.
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: true))), now: 11), [])
        XCTAssertNil(machine.candidate)
        XCTAssertEqual(machine.pendingProposal, fallback)

        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: fallback.id, accepted: true))), now: 12),
                       [.openData(.bluetooth), .wake(at: 27)])
        XCTAssertNil(machine.proposalDeadline)
        XCTAssertEqual(machine.handle(.dataReady(.bluetooth), now: 12.5), [])
        XCTAssertEqual(machine.status, .online(.bluetooth))
        XCTAssertEqual(machine.handle(.tick, now: 20), [], "the answered proposal's wake finds nothing")
        XCTAssertEqual(machine.proposalTimeouts, 1)
    }

    /// Peer Wi-Fi only has nothing to fall back to: each unanswered proposal is retried with the
    /// existing bounded data backoff, with a visible reason, until the budget is spent.
    func testUnansweredProposalInAManualModeRetriesWithinTheBudget() {
        var machine = makeMachine(mode: .peerWiFiOnly)
        machine.establishControl()
        var now: TimeInterval = 0
        var proposed = 1
        for _ in 0..<50 {
            guard machine.pendingProposal != nil, let deadline = machine.proposalDeadline else { break }
            now = deadline
            let expired = machine.handle(.tick, now: now)
            XCTAssertTrue(proposals(expired).isEmpty, "nothing else the mode allows")
            XCTAssertEqual(machine.status, .offline(.dataPathFailed(.peerWiFi)))
            guard case .wake(let at)? = expired.last else { break }  // budget spent
            XCTAssertGreaterThan(at, now)
            now = at
            let retry = machine.handle(.tick, now: now)
            XCTAssertEqual(proposals(retry).map(\.transport), [.peerWiFi])
            XCTAssertEqual(wakes(retry), [now + 10])
            proposed += 1
        }
        XCTAssertEqual(proposed, 1 + SessionConfiguration().dataRetryAttempts)
        XCTAssertEqual(machine.proposalTimeouts, proposed)
        XCTAssertNil(machine.pendingProposal)
        XCTAssertEqual(machine.handle(.tick, now: now + 1_000), [], "no retry after the budget")

        // A new user choice gets a fresh attempt, as after any failure.
        XCTAssertEqual(proposals(machine.handle(.userSelectMode(.auto), now: now + 1_001)).map(\.transport), [.peerWiFi])
    }

    /// A mode change the gateway never answers: the path the new mode does not allow stays only
    /// while a replacement is negotiated, then stops with a reason (D19).
    func testUnansweredModeChangeRetiresTheDisallowedPath() {
        var machine = makeMachine(mode: .peerWiFiOnly)
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(proposals(machine.handle(.userSelectMode(.bluetoothOnly), now: 1)).map(\.transport), [.bluetooth])
        XCTAssertEqual(machine.active, .peerWiFi, "make before break while the proposal is pending")
        let expired = machine.handle(.tick, now: 11)
        XCTAssertTrue(expired.contains(.closeData(.peerWiFi)), "Bluetooth only never keeps peer Wi-Fi")
        XCTAssertNil(machine.active)
        XCTAssertEqual(machine.status, .offline(.dataPathFailed(.bluetooth)))
        XCTAssertFalse(wakes(expired).isEmpty, "bounded retry")
    }

    func testControlLossEndsTheProposalDeadline() {
        var machine = makeMachine()
        machine.establishControl()
        XCTAssertNotNil(machine.proposalDeadline)
        _ = machine.handle(.controlLost, now: 5)
        XCTAssertNil(machine.pendingProposal)
        XCTAssertNil(machine.proposalDeadline)
        XCTAssertTrue(proposals(machine.handle(.tick, now: 10)).isEmpty)
        XCTAssertEqual(machine.proposalTimeouts, 0)
    }

    // MARK: Coordinator

    private func onBluetoothInAuto() -> TransportCoordinator<FixedRandom> {
        var coordinator = TransportCoordinator(machine: makeMachine(mode: .bluetoothOnly), random: FixedRandom(value: 0.5))
        _ = coordinator.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = coordinator.handle(.userConnect(phone), now: 0)
        _ = coordinator.handle(.controlConnected(phone), now: 0)
        _ = coordinator.handle(.peerAuthenticated(phone), now: 0)
        _ = coordinator.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: 0)
        _ = coordinator.handle(.received(.capabilities(CapabilityAdvert(dataTransports: allWireless))), now: 0)
        let first = coordinator.machine.pendingProposal!
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), now: 0)
        _ = coordinator.handle(.dataReady(.bluetooth), now: 0)
        _ = coordinator.handle(.userSelectMode(.auto), now: 0)
        XCTAssertEqual(coordinator.status, .online(.bluetooth))
        return coordinator
    }

    /// An unanswered promotion is a failed promotion (D13): the working path stays and the policy
    /// backs off instead of proposing peer Wi-Fi again at the next sample.
    func testUnansweredPromotionKeepsBLEAndBacksOff() {
        var coordinator = onBluetoothInAuto()
        let promotion = proposals(coordinator.handle(.policyRecommends(.peerWiFi), now: 1))
        XCTAssertEqual(promotion.map(\.transport), [.peerWiFi])
        XCTAssertEqual(coordinator.handle(.tick, now: 11), [])
        XCTAssertEqual(coordinator.failedPromotionCount, 1)
        XCTAssertEqual(coordinator.policy.promotionRetryNotBefore, 12, "first delay 1 s")
        XCTAssertEqual(coordinator.status, .online(.bluetooth))
        XCTAssertNil(coordinator.machine.pendingProposal)
        // The late acceptance opens nothing.
        XCTAssertEqual(coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: promotion[0].id, accepted: true))),
                                         now: 11.5), [])
        XCTAssertNil(coordinator.machine.candidate)
    }

    /// The policy has no demotion backoff, so the coordinator keeps one: a demotion the gateway
    /// never answers is not proposed again at the next sample, and the delay grows until a
    /// demotion succeeds.
    func testUnansweredDemotionBacksOffUntilTheActiveTransportChanges() {
        var coordinator = TransportCoordinator(machine: makeMachine(), random: FixedRandom(value: 0.5))
        _ = coordinator.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = coordinator.handle(.userConnect(phone), now: 0)
        _ = coordinator.handle(.controlConnected(phone), now: 0)
        _ = coordinator.handle(.peerAuthenticated(phone), now: 0)
        _ = coordinator.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: 0)
        _ = coordinator.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 0)
        let first = coordinator.machine.pendingProposal!
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), now: 0)
        _ = coordinator.handle(.dataReady(.peerWiFi), now: 0)
        XCTAssertEqual(coordinator.status, .online(.peerWiFi))

        func idle(_ time: TimeInterval) -> [SessionEffect] {
            coordinator.observe(DemandSample(time: time, offeredBytesPerSecond: 0, queuedBytes: 0))
        }
        for second in 1...60 { XCTAssertEqual(idle(Double(second)), [], "t=\(second)") }
        let demotion = proposals(idle(61))
        XCTAssertEqual(demotion.map(\.transport), [.bluetooth], "60 s of low demand")

        XCTAssertEqual(coordinator.handle(.tick, now: 71), [], "unanswered: peer Wi-Fi keeps the data")
        XCTAssertEqual(coordinator.failedDemotionCount, 1)
        XCTAssertEqual(coordinator.demotionRetryNotBefore, 72)
        XCTAssertEqual(coordinator.failedPromotionCount, 0)
        XCTAssertEqual(idle(71.5), [], "backing off")
        XCTAssertEqual(coordinator.lastRecommendation, .demote, "the policy would demote")

        let again = proposals(idle(72))
        XCTAssertEqual(again.map(\.transport), [.bluetooth])
        XCTAssertEqual(coordinator.handle(.tick, now: 82), [])
        XCTAssertEqual(coordinator.failedDemotionCount, 2)
        XCTAssertEqual(coordinator.demotionRetryNotBefore, 83.5, "the second delay is longer")

        // A demotion that is answered and comes up clears the backoff.
        let third = proposals(idle(84))
        XCTAssertEqual(third.map(\.transport), [.bluetooth])
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: third[0].id, accepted: true))), now: 84)
        XCTAssertEqual(coordinator.handle(.dataReady(.bluetooth), now: 84.5), [.closeData(.peerWiFi)])
        XCTAssertEqual(coordinator.status, .online(.bluetooth))
        XCTAssertEqual(coordinator.demotionRetryNotBefore, -Double.infinity)
    }

    /// A rejected demotion backs off the same way; before D1.6 it was proposed again every sample.
    func testRejectedDemotionBacksOff() {
        var coordinator = TransportCoordinator(machine: makeMachine(), random: FixedRandom(value: 0.5))
        _ = coordinator.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = coordinator.handle(.userConnect(phone), now: 0)
        _ = coordinator.handle(.controlConnected(phone), now: 0)
        _ = coordinator.handle(.peerAuthenticated(phone), now: 0)
        _ = coordinator.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 0)
        let first = coordinator.machine.pendingProposal!
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), now: 0)
        _ = coordinator.handle(.dataReady(.peerWiFi), now: 0)
        var demotion: [ModeProposal] = []
        for second in 1...61 {
            demotion = proposals(coordinator.observe(DemandSample(time: Double(second), offeredBytesPerSecond: 0, queuedBytes: 0)))
        }
        XCTAssertEqual(demotion.map(\.transport), [.bluetooth])
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: demotion[0].id, accepted: false, reason: "busy"))), now: 61)
        XCTAssertEqual(coordinator.failedDemotionCount, 1)
        XCTAssertEqual(coordinator.observe(DemandSample(time: 61.5, offeredBytesPerSecond: 0, queuedBytes: 0)), [])
        XCTAssertEqual(coordinator.status, .online(.peerWiFi))
    }

    // MARK: Gateway

    private func startedGateway(deadlines: ControlDeadlines = ControlDeadlines()) -> GatewayMachine {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything, controlDeadlines: deadlines)
        _ = gateway.handle(.userStart, now: 0)
        return gateway
    }

    /// A central that connects and never finishes the handshake is disconnected at the deadline.
    func testGatewayDropsAControlLinkThatNeverAuthenticates() {
        var gateway = startedGateway()
        XCTAssertEqual(gateway.handle(.controlConnected, now: 0), [.wake(at: 10)])
        XCTAssertEqual(gateway.status, .authenticating)
        XCTAssertEqual(gateway.handle(.tick, now: 9.9), [])
        XCTAssertEqual(gateway.handle(.tick, now: 10), [.disconnectControl])
        XCTAssertFalse(gateway.controlUp)
        XCTAssertNil(gateway.authenticationDeadline)
        XCTAssertEqual(gateway.authenticationTimeouts, 1)
        XCTAssertEqual(gateway.status, .waitingForClient)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 11), [], "too late: that link is gone")
        XCTAssertNil(gateway.client)
    }

    func testGatewayAuthenticationInTimeEndsTheDeadline() {
        var gateway = startedGateway()
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertFalse(gateway.handle(.clientAuthenticated(mac), now: 1).isEmpty)
        XCTAssertNil(gateway.authenticationDeadline)
        XCTAssertEqual(gateway.handle(.tick, now: 10), [])
        XCTAssertEqual(gateway.status, .clientConnected(mac))
        XCTAssertEqual(gateway.authenticationTimeouts, 0)
    }

    func testGatewayDropsAnUnpairedClientAtTheDeadline() {
        var gateway = startedGateway()
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(PeerID("stranger")), now: 1), [])
        XCTAssertEqual(gateway.handle(.tick, now: 10), [.disconnectControl])
    }

    /// Live data keeps the gateway's grace window from the first loss; a reconnection that never
    /// authenticates neither extends it nor holds the link.
    func testGatewayTimeoutKeepsTheGraceWindowFromTheFirstLoss() {
        var gateway = startedGateway()
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gateway.handle(.controlLost, now: 5), [.wake(at: 35)])
        XCTAssertEqual(gateway.handle(.controlConnected, now: 6), [.wake(at: 16)])
        XCTAssertEqual(gateway.handle(.tick, now: 16), [.disconnectControl, .wake(at: 35)])
        XCTAssertEqual(gateway.status, .controlRecovering(mac))
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertNil(gateway.active)
    }

    /// Pairing on a running gateway waits for both users to compare a code, far longer than the
    /// authentication deadline, under its own bounded timeouts. It suspends the deadline, and a
    /// link still unauthenticated when it ends gets a full deadline from then.
    func testPairingSuspendsTheGatewayDeadline() {
        var gateway = startedGateway()
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.pairingInProgress(false), now: 0.5), [], "no pairing ran: the deadline stands")
        XCTAssertEqual(gateway.authenticationDeadline, 10)
        XCTAssertEqual(gateway.handle(.pairingInProgress(true), now: 1), [])
        XCTAssertTrue(gateway.pairingInProgress)
        XCTAssertEqual(gateway.handle(.tick, now: 10), [])
        XCTAssertEqual(gateway.handle(.tick, now: 100), [])
        XCTAssertTrue(gateway.controlUp)
        XCTAssertEqual(gateway.handle(.pairingInProgress(false), now: 130), [.wake(at: 140)])
        XCTAssertEqual(gateway.handle(.tick, now: 139), [])
        XCTAssertEqual(gateway.handle(.tick, now: 140), [.disconnectControl])

        // The pairing flag ends with its link, and ending pairing on an authenticated link does nothing.
        _ = gateway.handle(.controlConnected, now: 150)
        _ = gateway.handle(.pairingInProgress(true), now: 151)
        _ = gateway.handle(.controlLost, now: 152)
        XCTAssertFalse(gateway.pairingInProgress)
        _ = gateway.handle(.controlConnected, now: 160)
        _ = gateway.handle(.clientAuthenticated(mac), now: 161)
        _ = gateway.handle(.pairingInProgress(true), now: 161.5)
        XCTAssertEqual(gateway.handle(.pairingInProgress(false), now: 162), [])
        XCTAssertNil(gateway.authenticationDeadline)
    }

    // MARK: Two ends

    /// The CoordinatorRig's held handshake never completes: the gateway's deadline drops the link,
    /// the Mac hears of the loss and recovers, and the next connection authenticates.
    func testBothEndsRecoverFromAHandshakeThatNeverCompletes() {
        let rig = CoordinatorRig()
        rig.holdAuthentication = true
        rig.start()
        XCTAssertEqual(rig.status, .authenticating)
        rig.advance(to: 10)
        XCTAssertEqual(rig.gateway.authenticationTimeouts, 1)
        XCTAssertFalse(rig.gateway.controlUp)
        XCTAssertFalse(rig.coordinator.machine.controlUp)
        XCTAssertEqual(rig.status, .connectingControl)

        rig.holdAuthentication = false
        rig.advance(to: 12)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.gateway.status, .serving(rig.mac, .peerWiFi))
    }

    func testSilentHandshakeScenarioReplays() {
        XCTAssertNoThrow(try SoakWorld(seed: 0x70F5_C0DE, family: .faults, silentHandshakes: true).run(steps: 200))
    }

    func testLostDecisionScenarioReplays() {
        XCTAssertNoThrow(try SoakWorld(seed: 0x70F5_C0DF, family: .faults, lostDecisions: true).run(steps: 200))
    }
}
