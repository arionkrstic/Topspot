import XCTest
import TopspotCore

/// An explicit successful new Connect should not inherit the old session's Wi-Fi retry ban.
final class OvernightL4RetryScopeTests: XCTestCase {
    private typealias C = TransportCoordinator<FixedRandom>
    private let a = PeerID("fixture-a"), b = PeerID("fixture-b")

    private func demand(_ now: Double) -> DemandSample {
        .init(time: now, offeredBytesPerSecond: 0, queuedBytes: 100_000)
    }

    // BLE alone is ready first. The peer then advertises Wi-Fi, but only demand can promote.
    private func bind(_ c: inout C, _ id: PeerID, _ t: Double, connect: Bool = true) throws {
        if connect { _ = c.handle(.userConnect(id), now: t) }
        _ = c.handle(.controlConnected(id), now: t + 0.01)
        _ = c.handle(.peerAuthenticated(id), now: t + 0.02)
        _ = c.handle(.received(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth]))), now: t + 0.03)
        let proposal = try XCTUnwrap(c.machine.pendingProposal)
        XCTAssertEqual(proposal.transport, .bluetooth)
        _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: t + 0.04)
        _ = c.handle(.dataReady(.bluetooth), now: t + 0.05)
        _ = c.handle(.received(.capabilities(CapabilityAdvert(dataTransports: allWireless))), now: t + 0.06)
        XCTAssertEqual(c.machine.active, .bluetooth)
        XCTAssertNil(c.machine.pendingProposal)
    }

    private func spent() throws -> C {
        var config = PolicyConfiguration()
        config.promotionBackoffAttempts = 1 // one delayed retry, then stop until a new user session
        let machine = SessionMachine(pairedPeers: [a, b], localTransports: allWireless,
                                     mode: .auto, random: FixedRandom(value: 0.5))
        var c = C(machine: machine, policy: .init(configuration: config), random: FixedRandom(value: 0.5))
        _ = c.handle(.bluetoothChanged(.poweredOn), now: 0)
        try bind(&c, a, 0)
        for t in [1.0, 3.0] {
            let proposal = try XCTUnwrap(proposals(c.observe(demand(t))).first)
            XCTAssertEqual(proposal.transport, .peerWiFi)
            _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: false))), now: t)
        }
        XCTAssertEqual(c.policy.promotionRetryNotBefore, .infinity)
        XCTAssertTrue(c.observe(demand(8)).isEmpty)
        return c
    }

    func testDisconnectConnectGivesNewSessionOneFreshBudget() throws {
        var c = try spent()
        _ = c.handle(.userDisconnect, now: 9)
        try bind(&c, a, 10)
        let next = try XCTUnwrap(proposals(c.observe(demand(11))).first)
        XCTAssertEqual(next.transport, .peerWiFi)
        XCTAssertEqual(c.failedPromotionCount, 2, "lifetime diagnostics remain intact")
        _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: next.id, accepted: false))), now: 11)
        XCTAssertTrue(c.observe(demand(11.5)).isEmpty, "fresh does not mean unlimited immediate retries")
        XCTAssertEqual(proposals(c.observe(demand(12))).map(\.transport), [.peerWiFi])
    }

    func testDifferentPairedPeerDoesNotInheritOtherPeersBudget() throws {
        var c = try spent()
        try bind(&c, b, 9)
        XCTAssertEqual(proposals(c.observe(demand(10))).map(\.transport), [.peerWiFi])
    }

    func testConnectAfterRemoteGoodbyeGetsFreshSessionBudget() throws {
        var c = try spent()
        _ = c.handle(.received(.goodbye), now: 9)
        try bind(&c, a, 10)
        XCTAssertEqual(proposals(c.observe(demand(11))).map(\.transport), [.peerWiFi])
    }

    func testDuplicateConnectUnknownPeerAndTransportRecoveryCannotResetSpentBudget() throws {
        var c = try spent()
        _ = c.handle(.userConnect(a), now: 9)
        _ = c.handle(.userConnect(PeerID("fixture-unpaired")), now: 9.1)
        XCTAssertEqual(c.machine.target, a)
        XCTAssertEqual(c.policy.promotionRetryNotBefore, .infinity)
        _ = c.handle(.controlLost, now: 10)
        _ = c.handle(.dataFailed(.bluetooth), now: 10)
        // Mode changes let the data path reconnect; neither a mode choice nor the
        // ordinary control retry is an explicit new session. The spent Wi-Fi budget stays.
        _ = c.handle(.userSelectMode(.bluetoothOnly), now: 10.1)
        _ = c.handle(.tick, now: 11.01)
        try bind(&c, a, 11.02, connect: false)
        _ = c.handle(.userSelectMode(.auto), now: 11.1)
        XCTAssertTrue(c.mayRecommend)
        XCTAssertTrue(c.observe(demand(12)).isEmpty)
        XCTAssertEqual(c.policy.promotionRetryNotBefore, .infinity)
    }
}
