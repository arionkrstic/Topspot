import Foundation
import XCTest
import TopspotCore

// A new BLE control link can reach the gateway before the loss of the old one: CoreBluetooth
// is not known to promise that `didUnsubscribeFrom` for a central comes before its next
// `didSubscribeTo`, and `ControlPeripheral` reports a repeated subscription by the client it
// holds as a new `onClientSubscribed`, which `GatewayController` turns into `controlConnected`.
// Before this fix the gateway kept treating the old client's live data as served: the new link
// started unauthenticated but no grace window, so data flowed without authenticated control
// for the 10 s authentication deadline plus the 30 s grace (40 s), or with no bound at all while
// a pairing exchange held the link. D19 allows 30 s from the end of authenticated control and
// nothing extends it. `controlConnected` while control is up is now handled as the old link's
// loss first, in either order of events.

private let reconnectOther = PeerID("mac-B")
private let reconnectGraceSeconds: TimeInterval = 30

private func reconnectPropose(_ id: UInt32, _ transport: TransportKind) -> GatewayEvent {
    .received(.proposeMode(ModeProposal(id: id, mode: .auto, transport: transport)))
}

/// `mac` authenticated at t = 0 and served over peer Wi-Fi from t = 1.
private func reconnectServing() -> GatewayMachine {
    var gateway = GatewayMachine(pairedClients: [mac, reconnectOther], localTransports: [.bluetooth, .peerWiFi, .usb])
    _ = gateway.handle(.userStart, now: 0)
    _ = gateway.handle(.controlConnected, now: 0)
    _ = gateway.handle(.clientAuthenticated(mac), now: 0)
    _ = gateway.handle(reconnectPropose(1, .peerWiFi), now: 1)
    _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
    return gateway
}

/// Control is up, the client authenticated and the machine waits on nothing else.
private func reconnectAuthenticated(_ gateway: GatewayMachine) -> Bool {
    gateway.running && gateway.controlUp && gateway.client != nil && gateway.authenticationDeadline == nil
}

final class ReconnectGraceTests: XCTestCase {
    /// The new link arrives first and never authenticates: grace runs from its arrival, not from
    /// the missed authentication deadline 10 s later.
    func testNewLinkBeforeTheOldLossStartsTheGraceWindowAtOnce() {
        var gateway = reconnectServing()
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
        XCTAssertEqual(gateway.handle(.controlConnected, now: 5), [.wake(at: 15)])
        XCTAssertEqual(gateway.status, .controlRecovering(mac), "unauthenticated: not serving an authenticated client")
        XCTAssertEqual(gateway.nextDeadline, 15, "the new link's authentication deadline comes first")
        XCTAssertEqual(gateway.handle(.tick, now: 15), [.disconnectControl, .wake(at: 35)])
        XCTAssertEqual(gateway.handle(.tick, now: 34.9), [])
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)], "30 s after authenticated control ended at 5")
        XCTAssertNil(gateway.active)
        XCTAssertNil(gateway.client)
    }

    /// The old link's loss arrives after the new link: it neither restarts nor extends the window.
    func testOldLossAfterTheNewLinkKeepsTheWindowFromTheFirstLoss() {
        var gateway = reconnectServing()
        _ = gateway.handle(.controlConnected, now: 5)
        XCTAssertEqual(gateway.handle(.controlLost, now: 8), [.wake(at: 35)])
        _ = gateway.handle(.controlConnected, now: 20)  // and once more, never authenticating
        XCTAssertEqual(gateway.nextDeadline, 30)
        XCTAssertEqual(gateway.handle(.tick, now: 30), [.disconnectControl, .wake(at: 35)])
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertNil(gateway.active)
    }

    /// The usual order, loss then a new link, still recovers when the same Mac authenticates,
    /// and so does a new link that arrives first.
    func testTheSameMacRecoversInEitherOrder() {
        var lossFirst = reconnectServing()
        _ = lossFirst.handle(.controlLost, now: 5)
        _ = lossFirst.handle(.controlConnected, now: 6)
        XCTAssertFalse(lossFirst.handle(.clientAuthenticated(mac), now: 7).isEmpty)
        XCTAssertEqual(lossFirst.handle(.tick, now: 100), [])
        XCTAssertEqual(lossFirst.status, .serving(mac, .peerWiFi))

        var linkFirst = reconnectServing()
        _ = linkFirst.handle(.controlConnected, now: 5)
        XCTAssertFalse(linkFirst.handle(.clientAuthenticated(mac), now: 7).isEmpty)
        XCTAssertNil(linkFirst.nextDeadline, "authenticated again: no grace and no deadline left")
        XCTAssertEqual(linkFirst.handle(.tick, now: 100), [])
        XCTAssertEqual(linkFirst.status, .serving(mac, .peerWiFi))
        XCTAssertFalse(linkFirst.handle(reconnectPropose(2, .bluetooth), now: 101).isEmpty, "control counts again")

        // The old link's loss reported late, after the new link authenticated: the machine cannot
        // tell the links apart, so it takes the loss as the current link's. That shortens nothing
        // D19 allows and extends nothing: grace from that report.
        _ = linkFirst.handle(.controlLost, now: 102)
        XCTAssertEqual(linkFirst.nextDeadline, 132)
        XCTAssertEqual(linkFirst.handle(.tick, now: 132), [.closeData(.peerWiFi)])
    }

    /// Another paired Mac on the new link cannot take over the first Mac's data, whichever order
    /// the events come in; an unpaired central gets nothing and the window still closes the data.
    func testAnotherCentralCannotInheritTheDataPath() {
        var linkFirst = reconnectServing()
        _ = linkFirst.handle(.controlConnected, now: 5)
        XCTAssertEqual(linkFirst.handle(.clientAuthenticated(reconnectOther), now: 6), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertNil(linkFirst.active)
        XCTAssertNil(linkFirst.client)

        var lossFirst = reconnectServing()
        _ = lossFirst.handle(.controlLost, now: 5)
        _ = lossFirst.handle(.controlConnected, now: 6)
        XCTAssertEqual(lossFirst.handle(.clientAuthenticated(reconnectOther), now: 7), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertNil(lossFirst.active)

        var unpaired = reconnectServing()
        _ = unpaired.handle(.controlConnected, now: 5)
        XCTAssertEqual(unpaired.handle(.clientAuthenticated(stranger), now: 6), [])
        XCTAssertEqual(unpaired.handle(reconnectPropose(2, .bluetooth), now: 6), [], "no control before authentication")
        XCTAssertEqual(unpaired.handle(.dataLinkBound(.bluetooth), now: 7), [.closeData(.bluetooth)])
        XCTAssertEqual(unpaired.handle(.tick, now: 15), [.disconnectControl, .wake(at: 35)])
        XCTAssertEqual(unpaired.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertNil(unpaired.active)
    }

    /// A path armed for the old client closes with its link; it cannot bind under the new one,
    /// even after the same Mac authenticates again (it proposes afresh).
    func testAnArmOfTheOldLinkClosesWhenANewLinkArrives() {
        var gateway = reconnectServing()
        _ = gateway.handle(reconnectPropose(2, .bluetooth), now: 3)
        XCTAssertEqual(gateway.armed, .bluetooth)
        XCTAssertEqual(gateway.handle(.controlConnected, now: 5), [.closeData(.bluetooth), .wake(at: 15)])
        XCTAssertNil(gateway.armed)
        XCTAssertEqual(gateway.active, .peerWiFi, "live data keeps its bounded grace")
        _ = gateway.handle(.clientAuthenticated(mac), now: 6)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.bluetooth), now: 7), [.closeData(.bluetooth)])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    /// A control link with an authenticated client and no data: a new link starts from nothing.
    func testANewLinkForgetsAnAuthenticatedClientWithoutData() {
        var gateway = GatewayMachine(pairedClients: [mac, reconnectOther], localTransports: [.peerWiFi])
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        XCTAssertEqual(gateway.status, .clientConnected(mac))
        _ = gateway.handle(.controlConnected, now: 5)
        XCTAssertNil(gateway.client)
        XCTAssertEqual(gateway.status, .authenticating)
        XCTAssertEqual(gateway.handle(reconnectPropose(1, .peerWiFi), now: 6), [])
        XCTAssertFalse(gateway.handle(.clientAuthenticated(reconnectOther), now: 6).isEmpty,
                       "no data to inherit, so any paired Mac may start a session")
    }

    /// A pairing hold belongs to its link. Before the fix a hold that was set when the new link
    /// arrived suspended its authentication deadline, and with no grace window running the old
    /// client's data had no bound at all. A hold on the new link still suspends only the
    /// authentication deadline, never the grace window.
    func testAPairingHoldNeitherCarriesOverNorHoldsLiveData() {
        var carried = reconnectServing()
        _ = carried.handle(.pairingInProgress(true), now: 2)
        _ = carried.handle(.controlConnected, now: 5)
        XCTAssertFalse(carried.pairingInProgress)
        XCTAssertEqual(carried.nextDeadline, 15)
        XCTAssertEqual(carried.handle(.tick, now: 15), [.disconnectControl, .wake(at: 35)])
        XCTAssertEqual(carried.handle(.tick, now: 35), [.closeData(.peerWiFi)])

        var held = reconnectServing()
        _ = held.handle(.controlConnected, now: 5)
        _ = held.handle(.pairingInProgress(true), now: 6)
        XCTAssertEqual(held.nextDeadline, 35, "pairing suspends authentication, not the grace window")
        XCTAssertEqual(held.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertNil(held.active)
        XCTAssertTrue(held.controlUp, "the pairing exchange keeps its link")
    }

    /// Seeded scripts, checked at every event and at least once a second: in each episode `mac`
    /// authenticates and binds a path, then up to six disruptions follow (new links while control
    /// is up or down, losses, authentication by `mac`, another paired Mac or a stranger, pairing
    /// holds, proposals and links), each followed by up to 12 s, then up to 45 s more. Live data
    /// never outlives authenticated control by more than the grace window, only the client that
    /// bound it is served by it, and the same Mac still recovers it. Without the fix a Python
    /// model of the machine running these scripts found 2,550 breaches, the longest 75 s.
    func testDataNeverOutlivesAuthenticatedControlByMoreThanTheGrace() {
        let kinds: [TransportKind] = [.bluetooth, .peerWiFi, .usb]
        let peers = [mac, reconnectOther, stranger]
        var duplicates = 0
        var graceChecks = 0
        var recoveries = 0
        var violations = 0
        var firstViolation = ""
        for seed: UInt64 in [21, 22, 23, 24] {
            var random = SplitMix64(seed: seed)
            var gateway = GatewayMachine(pairedClients: [mac, reconnectOther], localTransports: Set(kinds))
            var now: TimeInterval = 0
            var lastAuthenticatedAt: TimeInterval = 0
            var wasAuthenticated = false
            var owner: PeerID?
            var proposal: UInt32 = 0

            func violation(_ text: String) {
                violations += 1
                if firstViolation.isEmpty { firstViolation = "seed \(seed) t=\(now): \(text)" }
            }
            func post(_ event: GatewayEvent) {
                if event == .controlConnected && gateway.controlUp { duplicates += 1 }
                let before = gateway.status
                _ = gateway.handle(event, now: now)
                if case .clientAuthenticated = event, case .controlRecovering = before,
                   case .serving = gateway.status { recoveries += 1 }
                let authenticated = reconnectAuthenticated(gateway)
                if authenticated || wasAuthenticated { lastAuthenticatedAt = now }
                wasAuthenticated = authenticated
                if case .dataLinkBound(let kind) = event, gateway.active == kind { owner = gateway.client }
                guard let active = gateway.active else { return }
                if gateway.client != owner { violation("\(active) serves a client that did not bind it after \(event)") }
                if !authenticated {
                    graceChecks += 1
                    if now - lastAuthenticatedAt > reconnectGraceSeconds + 1e-9 {
                        violation("\(active) still served \(now - lastAuthenticatedAt) s after authenticated control ended, after \(event)")
                    }
                }
            }
            /// Moves time on by `seconds`, ticking at every deadline and at least once a second.
            func advance(_ seconds: TimeInterval) {
                let end = now + seconds
                var steps = 0
                repeat {
                    now = max(now, min(gateway.nextDeadline ?? .infinity, now + 1, end))
                    post(.tick)
                    steps += 1
                } while now < end && steps < 10_000
            }

            _ = gateway.handle(.usbAttachment(true), now: 0)
            for _ in 0..<150 {
                if !gateway.running { post(.userStart) }
                if !gateway.controlUp { post(.controlConnected) }
                post(.clientAuthenticated(mac))
                proposal += 1
                post(reconnectPropose(proposal, random.pick([TransportKind.peerWiFi, .bluetooth])))
                advance(random.unit() * 2)
                if let armed = gateway.armed { post(.dataLinkBound(armed)) }
                if random.chance(30) {
                    proposal += 1
                    post(reconnectPropose(proposal, random.pick(kinds)))
                }
                for _ in 0..<(1 + random.below(6)) {
                    let event: GatewayEvent
                    switch random.below(10) {
                    case 0, 1, 2: event = .controlConnected  // often while control is still up
                    case 3: event = .controlLost
                    case 4: event = .clientAuthenticated(random.pick(peers))
                    case 5: event = .pairingInProgress(random.chance(60))
                    case 6:
                        proposal += 1
                        event = reconnectPropose(proposal, random.pick(kinds))
                    case 7: event = .dataLinkBound(random.pick(kinds))
                    case 8: event = .dataLinkClosed(random.pick(kinds))
                    default: event = .tick
                    }
                    post(event)
                    advance(random.unit() * 12)
                }
                advance(random.unit() * 45)
                if random.chance(15) { post(.userStop) }
            }
        }
        XCTAssertEqual(violations, 0, firstViolation)
        XCTAssertGreaterThan(duplicates, 100, "new links arrived while control was up")
        XCTAssertGreaterThan(graceChecks, 1_000, "live data ran without authenticated control")
        XCTAssertGreaterThan(recoveries, 20, "the same Mac recovered its data within the grace")
    }
}
