import Foundation
import XCTest
import TopspotCore

// MARK: - Data-path setup deadlines (D1.5)
//
// A data path the gateway accepted must become ready within its setup deadline, or both ends
// give up on it: the Mac closes its candidate and handles it as a failed setup (fallback,
// bounded retry), and the iPhone disarms the path and counts it. Before D1.5, when the iPhone's
// peer Wi-Fi dialer gave up it released its arm and told the Mac nothing, so the Mac stayed
// "establishing data" until control was lost or the mode changed. Logic only; no radio.

final class CandidateDeadlineTests: XCTestCase {
    private let mac = PeerID("mac-A")

    // MARK: Configuration

    func testDefaultsAreBoundedAndShorterForBLE() {
        let deadlines = DataSetupDeadlines()
        XCTAssertEqual(deadlines.seconds(for: .peerWiFi), 20)
        XCTAssertEqual(deadlines.seconds(for: .usb), 20)
        XCTAssertEqual(deadlines.seconds(for: .bluetooth), 15)
        XCTAssertEqual(SessionConfiguration().dataSetupDeadlines, deadlines)
        XCTAssertEqual(GatewayMachine(pairedClients: [], localTransports: []).dataSetupDeadlines, deadlines)
    }

    func testNoConfigurationWaitsForever() {
        let odd = DataSetupDeadlines(peerWiFi: .infinity, usb: -5, bluetooth: .nan)
        XCTAssertEqual(odd.seconds(for: .peerWiFi), DataSetupDeadlines.maximum)
        XCTAssertEqual(odd.seconds(for: .usb), DataSetupDeadlines.minimum)
        XCTAssertEqual(odd.seconds(for: .bluetooth), DataSetupDeadlines.maximum)
        XCTAssertEqual(DataSetupDeadlines(peerWiFi: 10_000).seconds(for: .peerWiFi), DataSetupDeadlines.maximum)
        XCTAssertEqual(DataSetupDeadlines(bluetooth: 0).seconds(for: .bluetooth), DataSetupDeadlines.minimum)
    }

    // MARK: Mac

    /// The defect: the iPhone armed peer Wi-Fi but never bound it. In Auto the Mac falls back to
    /// BLE at the deadline, through BLE control, and the gateway must accept BLE before it opens.
    func testPeerWiFiThatNeverBindsFallsBackToBLEAtItsDeadline() {
        var machine = makeMachine()
        machine.establishControl()
        let first = machine.pendingProposal!
        XCTAssertEqual(first.transport, .peerWiFi)
        let accepted = machine.handle(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), now: 1)
        XCTAssertEqual(accepted, [.openData(.peerWiFi), .wake(at: 21)])
        XCTAssertEqual(machine.candidateDeadline, 21)

        XCTAssertEqual(machine.handle(.tick, now: 20.9), [])
        XCTAssertEqual(machine.status, .establishingData(.peerWiFi))

        let expired = machine.handle(.tick, now: 21)
        XCTAssertEqual(expired, [.closeData(.peerWiFi),
                                 .send(.proposeMode(ModeProposal(id: first.id &+ 1, mode: .auto, transport: .bluetooth))),
                                 .wake(at: 31)])  // the fallback proposal's answer deadline (D1.6)
        XCTAssertNil(machine.candidate)
        XCTAssertNil(machine.candidateDeadline)
        XCTAssertEqual(machine.dataSetupTimeouts, 1)
        XCTAssertEqual(machine.lastDataSetupTimeout, .peerWiFi)
        XCTAssertFalse(machine.status.hasInternet)

        let fallback = machine.acceptPendingAndReady(now: 21.5)
        XCTAssertEqual(fallback, [])
        XCTAssertEqual(machine.status, .online(.bluetooth))
        XCTAssertEqual(machine.handle(.tick, now: 36.5), [], "the BLE deadline ended with readiness")
    }

    /// Peer Wi-Fi only has nothing to fall back to: each missed deadline is a failed setup with a
    /// visible reason, retried with the existing bounded backoff until the budget is spent.
    func testPeerWiFiOnlyRetriesWithinTheBudgetThenStaysOfflineWithAReason() {
        var machine = makeMachine(mode: .peerWiFiOnly)
        machine.establishControl()
        var now: TimeInterval = 0
        var opens = 0
        for _ in 0..<50 {
            guard let proposal = machine.pendingProposal else { break }
            XCTAssertEqual(proposal.transport, .peerWiFi)
            let accepted = machine.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: now)
            XCTAssertEqual(accepted, [.openData(.peerWiFi), .wake(at: now + 20)])
            opens += 1
            now += 20
            let expired = machine.handle(.tick, now: now)
            XCTAssertEqual(expired.first, .closeData(.peerWiFi))
            XCTAssertTrue(proposals(expired).isEmpty, "nothing else the mode allows")
            XCTAssertEqual(machine.status, .offline(.dataPathFailed(.peerWiFi)))
            guard expired.count == 2, case .wake(let at)? = expired.last else { break }  // budget spent
            XCTAssertGreaterThan(at, now)
            now = at
            XCTAssertEqual(proposals(machine.handle(.tick, now: now)).map(\.transport), [.peerWiFi])
        }
        XCTAssertEqual(opens, 1 + SessionConfiguration().dataRetryAttempts)
        XCTAssertEqual(machine.dataSetupTimeouts, opens)
        XCTAssertNil(machine.pendingProposal)
        XCTAssertNil(machine.candidate)
        XCTAssertEqual(machine.status, .offline(.dataPathFailed(.peerWiFi)))
        XCTAssertEqual(machine.handle(.tick, now: now + 1_000), [], "no retry after the budget")

        // A new user choice gets a fresh attempt, as after any failure.
        XCTAssertEqual(proposals(machine.handle(.userSelectMode(.auto), now: now + 1_001)).map(\.transport), [.peerWiFi])
    }

    /// A promotion that never binds leaves the working path alone (make before break).
    func testMissedDeadlineKeepsTheWorkingPath() {
        var machine = makeMachine(mode: .bluetoothOnly)
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.userSelectMode(.auto), now: 0)
        XCTAssertEqual(machine.status, .online(.bluetooth))
        let promotion = proposals(machine.handle(.policyRecommends(.peerWiFi), now: 1))
        XCTAssertEqual(promotion.map(\.transport), [.peerWiFi])
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: promotion[0].id, accepted: true))), now: 1),
                       [.openData(.peerWiFi), .wake(at: 21)])
        XCTAssertEqual(machine.handle(.tick, now: 21), [.closeData(.peerWiFi)])
        XCTAssertEqual(machine.status, .online(.bluetooth))
        XCTAssertEqual(machine.active, .bluetooth)
    }

    func testReadinessAControlLossOrAModeChangeEndsTheDeadline() {
        // Ready in time.
        var ready = makeMachine()
        ready.establishControl()
        ready.acceptPendingAndReady(now: 1)
        XCTAssertNil(ready.candidateDeadline)
        XCTAssertEqual(ready.handle(.tick, now: 21), [])
        XCTAssertEqual(ready.dataSetupTimeouts, 0)

        // Control lost first: the candidate closes with control, not at its deadline.
        var lost = makeMachine()
        lost.establishControl()
        let proposal = lost.pendingProposal!
        _ = lost.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 1)
        XCTAssertTrue(lost.handle(.controlLost, now: 2).contains(.closeData(.peerWiFi)))
        XCTAssertNil(lost.candidateDeadline)
        XCTAssertFalse(lost.handle(.tick, now: 21).contains(.closeData(.peerWiFi)))
        XCTAssertEqual(lost.dataSetupTimeouts, 0)

        // The user leaves the mode that allowed the candidate.
        var changed = makeMachine()
        changed.establishControl()
        let wifi = changed.pendingProposal!
        _ = changed.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: true))), now: 1)
        XCTAssertTrue(changed.handle(.userSelectMode(.bluetoothOnly), now: 2).contains(.closeData(.peerWiFi)))
        XCTAssertNil(changed.candidateDeadline)
        XCTAssertFalse(changed.handle(.tick, now: 21).contains(.closeData(.peerWiFi)))
        XCTAssertEqual(changed.dataSetupTimeouts, 0)
    }

    /// The wake left by an earlier candidate does not cut a later one short.
    func testAStaleWakeDoesNotExpireALaterCandidate() {
        var machine = makeMachine()
        machine.establishControl()
        let wifi = machine.pendingProposal!
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: true))), now: 0)
        let fallback = proposals(machine.handle(.dataFailed(.peerWiFi), now: 10))
        XCTAssertEqual(fallback.map(\.transport), [.bluetooth])
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: fallback[0].id, accepted: true))), now: 10),
                       [.openData(.bluetooth), .wake(at: 25)])
        XCTAssertEqual(machine.handle(.tick, now: 20), [], "peer Wi-Fi's old deadline")
        XCTAssertEqual(machine.candidate, .bluetooth)

        // BLE misses its own: every transport Auto allows has now failed, so a bounded retry.
        let expired = machine.handle(.tick, now: 25)
        XCTAssertEqual(expired.first, .closeData(.bluetooth))
        XCTAssertTrue(proposals(expired).isEmpty)
        XCTAssertTrue(expired.contains { if case .wake = $0 { return true }; return false })
        XCTAssertEqual(machine.status, .offline(.dataPathFailed(.bluetooth)))
        XCTAssertEqual(machine.lastDataSetupTimeout, .bluetooth)
    }

    func testEachTransportUsesItsOwnConfiguredDeadline() {
        var configuration = SessionConfiguration()
        configuration.dataSetupDeadlines = DataSetupDeadlines(peerWiFi: 3, usb: 4, bluetooth: 2)
        var usb = makeMachine(mode: .usbOnly, configuration: configuration)
        _ = usb.handle(.usbAttachment(true), now: 0)
        usb.establishControl()
        let cable = usb.pendingProposal!
        XCTAssertEqual(usb.handle(.received(.modeDecision(ModeDecision(proposalID: cable.id, accepted: true))), now: 1),
                       [.openData(.usb), .wake(at: 5)])
        XCTAssertEqual(usb.handle(.tick, now: 5).first, .closeData(.usb))
        XCTAssertEqual(usb.status, .offline(.dataPathFailed(.usb)))

        var ble = makeMachine(mode: .bluetoothOnly, configuration: configuration)
        ble.establishControl()
        let radio = ble.pendingProposal!
        XCTAssertEqual(ble.handle(.received(.modeDecision(ModeDecision(proposalID: radio.id, accepted: true))), now: 1),
                       [.openData(.bluetooth), .wake(at: 3)])
    }

    // MARK: Coordinator

    /// A peer Wi-Fi promotion that misses its deadline is a failed promotion (D13): the policy
    /// backs off instead of proposing peer Wi-Fi again at once.
    func testMissedPromotionDeadlineBacksOffInThePolicy() {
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

        let promotion = proposals(coordinator.handle(.policyRecommends(.peerWiFi), now: 1))
        XCTAssertEqual(promotion.map(\.transport), [.peerWiFi])
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: promotion[0].id, accepted: true))), now: 1)
        XCTAssertEqual(coordinator.failedPromotionCount, 0)
        XCTAssertEqual(coordinator.handle(.tick, now: 21), [.closeData(.peerWiFi)])
        XCTAssertEqual(coordinator.failedPromotionCount, 1)
        XCTAssertEqual(coordinator.status, .online(.bluetooth))
    }

    // MARK: Gateway

    private func connectedGateway(deadlines: DataSetupDeadlines = DataSetupDeadlines()) -> GatewayMachine {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything, dataSetupDeadlines: deadlines)
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        return gateway
    }

    func testArmedPathThatNeverBindsIsDisarmedAtItsDeadline() {
        var gateway = connectedGateway()
        let armed = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        XCTAssertEqual(armed, [.armData(.peerWiFi), .send(.modeDecision(ModeDecision(proposalID: 1, accepted: true))),
                               .wake(at: 21)])
        XCTAssertEqual(gateway.handle(.tick, now: 20.9), [])
        XCTAssertEqual(gateway.armed, .peerWiFi)
        XCTAssertEqual(gateway.handle(.tick, now: 21), [.closeData(.peerWiFi)])
        XCTAssertNil(gateway.armed)
        XCTAssertNil(gateway.armedDeadline)
        XCTAssertEqual(gateway.dataSetupTimeouts, 1)
        XCTAssertEqual(gateway.lastDataSetupTimeout, .peerWiFi)
        // A link that turns up after the deadline was not agreed any more.
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 22), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .clientConnected(mac))
    }

    func testBindingOrReArmingResetsTheGatewayDeadline() {
        var gateway = connectedGateway()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 2), [])
        XCTAssertEqual(gateway.handle(.tick, now: 21), [], "bound in time")

        // The client proposes BLE twice; the second acceptance starts a fresh deadline.
        XCTAssertTrue(gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .bluetooth))), now: 30)
                        .contains(.wake(at: 45)))
        XCTAssertTrue(gateway.handle(.received(.proposeMode(ModeProposal(id: 3, mode: .auto, transport: .bluetooth))), now: 40)
                        .contains(.wake(at: 55)))
        XCTAssertEqual(gateway.handle(.tick, now: 45), [])
        XCTAssertEqual(gateway.handle(.tick, now: 55), [.closeData(.bluetooth)])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi), "the working link is untouched")
    }

    /// The defect's own sequence: the dialer gives up and the gateway releases its arm without
    /// telling the Mac. Nothing is left armed, and no later wake closes anything.
    func testDialerGivingUpReleasesTheArmAndLeavesNothingToExpire() {
        var gateway = connectedGateway()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        XCTAssertEqual(gateway.handle(.dataLinkClosed(.peerWiFi), now: 10), [])
        XCTAssertNil(gateway.armed)
        XCTAssertEqual(gateway.handle(.tick, now: 21), [])
        XCTAssertEqual(gateway.dataSetupTimeouts, 0)
    }

    /// A client that proposes the active transport again cannot make the deadline close the
    /// working link: the arm is dropped and counted, the link keeps carrying data.
    func testDeadlineNeverClosesTheActiveLink() {
        var gateway = connectedGateway()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .peerWiFi))), now: 10)
        XCTAssertEqual(gateway.armed, .peerWiFi)
        XCTAssertEqual(gateway.handle(.tick, now: 30), [])
        XCTAssertNil(gateway.armed)
        XCTAssertEqual(gateway.dataSetupTimeouts, 1)
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    func testGatewayUsesItsConfiguredDeadlines() {
        var gateway = connectedGateway(deadlines: DataSetupDeadlines(peerWiFi: 5, usb: 6, bluetooth: 2))
        XCTAssertTrue(gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .bluetooth))), now: 1)
                        .contains(.wake(at: 3)))
        XCTAssertEqual(gateway.handle(.tick, now: 3), [.closeData(.bluetooth)])
    }

    // MARK: Two ends

    /// One deterministic replay of the soak's stalled-setup fault: the Mac's candidate is cleared
    /// at its deadline, and the session comes back online on the fallback.
    func testStalledSetupScenarioReplays() {
        XCTAssertNoThrow(try SoakWorld(seed: 0x70F5_5E70, family: .faults, stalledSetups: true).run(steps: 200))
    }
}
