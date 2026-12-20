import Foundation
import XCTest
import TopspotCore

final class PeerLossNoticeTests: XCTestCase {
    // These are the actual 1-byte-prefixed Codable wire shape, both machine drivers
    // and virtual monotonic time. No sockets, radio, credentials or OS routing.
    func testGatewayLossStartsBLEAgreementWithoutWaitingForMacSocketOrTimer() throws {
        var now: TimeInterval = 0
        let control = FakeControl(), data = FakeData(), clientClock = FakeScheduler()
        let client = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: clientClock, clock: { now })
        let gateway = GatewayDriver(machine: authenticatedGateway(), scheduler: FakeScheduler(), clock: { now })
        var sent: [ControlMessage] = []
        gateway.onEffects = { for effect in $0 { if case .send(let message) = effect { sent.append(message) } } }
        func takeReply() throws -> Data { encoded(try XCTUnwrap(sent.popLast())) }
        func newestProposal() throws -> ControlMessage {
            guard case .proposeMode = control.sent.last else {
                XCTFail("client has not proposed a path"); throw CocoaError(.coderInvalidValue)
            }
            return try XCTUnwrap(control.sent.last)
        }
        connectDriver(client)
        client.receiveControl(encoded(.gatewayStatus(.init(cellularAvailable: true))))
        client.receiveControl(encoded(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth]))))
        gateway.post(.received(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth]))))
        gateway.post(.received(try ControlCodec.decode(encoded(try newestProposal()))))
        client.receiveControl(try takeReply())
        gateway.post(.dataLinkBound(.peerWiFi))
        client.post(.dataReady(.peerWiFi))
        XCTAssertEqual(gateway.machine.active, .peerWiFi)
        XCTAssertEqual(client.machine.active, .peerWiFi)

        now = 10.003
        gateway.post(.dataLinkClosed(.peerWiFi))
        let notice = try takeReply()
        let n = control.sent.count
        client.receiveControl(notice)
        XCTAssertEqual(data.log.last, "close peerWiFi")
        XCTAssertNil(client.machine.active)
        XCTAssertEqual(client.machine.pendingProposal?.transport, .bluetooth)
        client.receiveControl(notice)
        XCTAssertEqual(control.sent.count, n + 1, "a repeated loss must not duplicate the proposal")
        XCTAssertFalse(data.log.contains("open bluetooth"), "peer loss alone never authorizes BLE data")
        gateway.post(.received(try ControlCodec.decode(encoded(try newestProposal()))))
        client.receiveControl(try takeReply())
        gateway.post(.dataLinkBound(.bluetooth))
        client.post(.dataReady(.bluetooth))
        XCTAssertEqual(client.machine.active, .bluetooth)
        XCTAssertEqual(gateway.machine.active, .bluetooth)

        // Even after peer Wi-Fi wins a later agreement of the same kind, the old
        // notice cannot retire that replacement.
        client.post(.policyRecommends(.peerWiFi))
        gateway.post(.received(try newestProposal()))
        client.receiveControl(try takeReply())
        gateway.post(.dataLinkBound(.peerWiFi))
        client.post(.dataReady(.peerWiFi))
        let log = data.log
        client.receiveControl(notice)
        XCTAssertEqual(client.machine.active, .peerWiFi)
        XCTAssertEqual(data.log, log)
    }

    func testLossNoticeCannotRetirePathKeptAcrossControlReconnect() throws {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let client = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: scheduler, clock: { 1 })
        bringOnline(client, control)
        let notice = encoded(.gatewayStatus(.init(cellularAvailable: true, lostPeerProposalID: 1)))
        client.post(.controlLost)
        let previous = data.log
        client.receiveControl(notice)
        client.post(.controlConnected(phone))
        client.receiveControl(notice)
        client.post(.peerAuthenticated(phone))
        client.receiveControl(encoded(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth]))))
        client.receiveControl(notice)
        XCTAssertEqual(data.log, previous)
        XCTAssertEqual(client.machine.active, .peerWiFi)

        var gateway = authenticatedGateway(servingPeerWiFi: true)
        _ = gateway.handle(.received(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth]))), now: 2)
        _ = gateway.handle(.controlLost, now: 3)
        _ = gateway.handle(.controlConnected, now: 4)
        _ = gateway.handle(.clientAuthenticated(mac), now: 5)
        _ = gateway.handle(.received(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth]))), now: 5)
        XCTAssertFalse(gateway.handle(.dataLinkClosed(.peerWiFi), now: 6).contains {
            if case .send(.gatewayStatus) = $0 { return true }; return false
        })
    }

    func testGatewayLossDuringPendingLocalBindRetainsIncumbent() throws {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let client = SessionDriver(machine: makeMachine(mode: .bluetoothOnly), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: scheduler, clock: { 1 })
        bringOnline(client, control)
        client.post(.userSelectMode(.auto))
        client.post(.policyRecommends(.peerWiFi))
        let proposal = try XCTUnwrap(client.machine.pendingProposal)
        client.receiveControl(encoded(.modeDecision(.init(proposalID: proposal.id, accepted: true))))
        XCTAssertEqual(client.machine.active, .bluetooth)
        client.receiveControl(encoded(.gatewayStatus(.init(cellularAvailable: true, lostPeerProposalID: proposal.id))))
        XCTAssertNil(client.machine.candidate)
        XCTAssertEqual(client.machine.active, .bluetooth)
        XCTAssertEqual(client.coordinator.failedPromotionCount, 1)
        XCTAssertEqual(data.log.suffix(2), ["open peerWiFi", "close peerWiFi"])
    }

    func testOlderPeerSeesUnchangedOrdinaryStatusAndNoNewReports() throws {
        struct OldStatus: Codable { let cellularAvailable: Bool }
        enum OldMessage: Codable { case gatewayStatus(OldStatus) }
        let ordinary = encoded(.gatewayStatus(.init(cellularAvailable: true)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(OldMessage.gatewayStatus(OldStatus(cellularAvailable: true)))
        XCTAssertEqual(ordinary, Data([UInt8(ControlCodec.version)]) + old)
        XCTAssertEqual(try ControlCodec.decode(ordinary), .gatewayStatus(.init(cellularAvailable: true)))
        let notice = encoded(.gatewayStatus(.init(cellularAvailable: false, lostPeerProposalID: 7)))
        if case .gatewayStatus(let status) = try JSONDecoder().decode(OldMessage.self, from: notice.dropFirst()) {
            XCTAssertFalse(status.cellularAvailable)
        }

        var gateway = authenticatedGateway(servingPeerWiFi: true)
        _ = gateway.handle(.received(.capabilities(.init(dataTransports: [.peerWiFi, .bluetooth], features: []))), now: 1)
        XCTAssertEqual(gateway.handle(.dataLinkClosed(.peerWiFi), now: 2), [])
    }
}
