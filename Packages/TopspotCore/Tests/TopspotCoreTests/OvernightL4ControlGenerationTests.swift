import XCTest
import TopspotCore

/// Reconnection facts must not inherit a pending delay measurement from the old control link.
final class OvernightL4ControlGenerationTests: XCTestCase {
    private func reading(_ time: Double, queued: Int = 0, age: Double = 0) -> DemandReading {
        .init(time: time, bytesFromApps: UInt64((time * 100).rounded()), bytesForApps: 0,
              queuedBytes: queued, oldestQueuedAge: age)
    }

    private func delayedThenLost() throws -> TransportCoordinator<FixedRandom> {
        var c = coordinatorOnBluetoothInAuto()
        _ = c.record(reading(1))
        let ping = try XCTUnwrap(c.record(reading(2)).effects.compactMap { e -> ControlPing? in
            if case .send(.ping(let ping)) = e { return ping }; return nil
        }.first)
        _ = c.handle(.received(.pong(ping)), now: 2.8)
        XCTAssertEqual(try XCTUnwrap(c.lastControlRoundTrip), 0.8, accuracy: 1e-9)
        // Same ordering as the Mac on losing a BLE link that was carrying both roles.
        _ = c.handle(.controlLost, now: 2.9)
        _ = c.handle(.dataFailed(.bluetooth), now: 2.9)
        return c
    }

    func testQuietReconnectedDataDoesNotPromoteOnPriorControlsRoundTrip() throws {
        var c = try delayedThenLost()
        _ = c.handle(.userSelectMode(.bluetoothOnly), now: 3)
        _ = c.handle(.tick, now: 3.95)
        _ = c.handle(.controlConnected(phone), now: 4)
        _ = c.handle(.peerAuthenticated(phone), now: 4.01)
        _ = c.handle(.received(.capabilities(CapabilityAdvert(dataTransports: allWireless, features: .supported))), now: 4.02)
        let proposal = try XCTUnwrap(c.machine.pendingProposal)
        XCTAssertEqual(proposal.transport, .bluetooth)
        _ = c.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 4.03)
        _ = c.handle(.dataReady(.bluetooth), now: 4.04)
        _ = c.handle(.userSelectMode(.auto), now: 4.05)
        let step = c.record(reading(4.1))
        let measured = try XCTUnwrap(step.measurement)
        XCTAssertNil(c.lastControlRoundTrip)
        XCTAssertNil(measured.sample.interactiveLatency)
        XCTAssertEqual(measured.bytes, 210, "do not discard the unrelated application byte counters")
        XCTAssertTrue(proposals(step.effects).isEmpty)
        XCTAssertEqual(c.lastRecommendation, .stay)
    }

    func testLossDiscardsPriorRoundTripButKeepsRealQueueAndItsAge() throws {
        var c = try delayedThenLost()
        let step = c.record(reading(3.1, queued: 37, age: 0.125))
        let measured = try XCTUnwrap(step.measurement)
        XCTAssertNil(c.lastControlRoundTrip)
        XCTAssertEqual(measured.sample.queuedBytes, 37)
        XCTAssertEqual(try XCTUnwrap(measured.sample.interactiveLatency), 0.125)
    }
}
