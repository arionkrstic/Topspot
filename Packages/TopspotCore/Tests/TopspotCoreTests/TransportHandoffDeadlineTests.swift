import Foundation
import XCTest
import TopspotCore

final class TransportHandoffDeadlineTests: XCTestCase {
    /// A delayed main queue can deliver a replacement's ready callback before the
    /// already-due wake. Its validity must not depend on which callback runs first.
    func testClientUsesAbsoluteDeadlineWhenReplacingAWorkingLink() throws {
        for offset: TimeInterval in [-0.01, 0, 0.01] {
            var now: TimeInterval = 0
            let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
            let driver = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5),
                                       control: control, data: data, scheduler: scheduler, clock: { now })
            bringOnline(driver, control)
            driver.post(.policyRecommends(.bluetooth))
            let proposal = try XCTUnwrap(driver.machine.pendingProposal)
            driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
            now = try XCTUnwrap(driver.machine.candidateDeadline) + offset
            driver.post(.dataReady(.bluetooth))
            let timely = offset < 0
            XCTAssertEqual(driver.machine.active, timely ? .bluetooth : .peerWiFi)
            XCTAssertNil(driver.machine.candidate)
            XCTAssertEqual(driver.machine.dataSetupTimeouts, timely ? 0 : 1)
            XCTAssertEqual(driver.coordinator.failedDemotionCount, timely ? 0 : 1)
            XCTAssertEqual(data.log.last, timely ? "close peerWiFi" : "close bluetooth")
            let calls = data.log
            driver.post(.tick)
            XCTAssertEqual(data.log, calls, "stale scheduled wake cannot close another link")
        }
    }

    func testGatewayUsesAbsoluteDeadlineWhenReplacingAWorkingLink() throws {
        for offset: TimeInterval in [-0.01, 0, 0.01] {
            var now: TimeInterval = 2
            let driver = GatewayDriver(machine: authenticatedGateway(servingPeerWiFi: true),
                                       scheduler: FakeScheduler(), clock: { now })
            var closed: [TransportKind] = []
            driver.onEffects = { effects in
                for effect in effects { if case .closeData(let kind) = effect { closed.append(kind) } }
            }
            driver.post(propose(2, .auto, .bluetooth))
            now = try XCTUnwrap(driver.machine.armedDeadline) + offset
            driver.post(.dataLinkBound(.bluetooth))
            let timely = offset < 0
            XCTAssertEqual(driver.machine.active, timely ? .bluetooth : .peerWiFi)
            XCTAssertNil(driver.machine.armed)
            XCTAssertEqual(driver.machine.dataSetupTimeouts, timely ? 0 : 1)
            XCTAssertEqual(closed, [timely ? .peerWiFi : .bluetooth])
            driver.post(.tick)
            XCTAssertEqual(closed.count, 1)
        }
    }
}
