import Foundation
import XCTest
import TopspotCore

final class GatewayMachineTests: XCTestCase {
    private let mac = PeerID("mac-A")
    private let other = PeerID("mac-B")

    private func connected(transports: Set<TransportKind> = [.bluetooth, .peerWiFi, .usb]) -> GatewayMachine {
        var gateway = GatewayMachine(pairedClients: [mac, other], localTransports: transports)
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.cellularChanged(true), now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        return gateway
    }

    private func decision(_ effects: [GatewayEffect]) -> ModeDecision? {
        for effect in effects { if case .send(.modeDecision(let d)) = effect { return d } }
        return nil
    }

    func testStartAdvertisesAndStopEndsEverything() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 2)
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
        XCTAssertEqual(gateway.handle(.userStop, now: 3),
                       [.send(.goodbye), .closeData(.peerWiFi), .disconnectControl, .stopAdvertising])
        XCTAssertEqual(gateway.status, .stopped)
    }

    func testNothingIsAnsweredBeforeAuthentication() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: [.peerWiFi])
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        let effects = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 0)
        XCTAssertEqual(effects, [])
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 0), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .authenticating)
    }

    func testUnpairedClientIsIgnored() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: [.peerWiFi])
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(PeerID("stranger")), now: 0), [])
        XCTAssertNil(gateway.client)
    }

    func testAuthenticationAdvertisesCapabilitiesAndCellular() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: [.peerWiFi, .bluetooth])
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 0), [
            .send(.capabilities(CapabilityAdvert(dataTransports: [.peerWiFi, .bluetooth]))),
            .send(.gatewayStatus(GatewayStatus(cellularAvailable: false))),
        ])
    }

    func testAcceptedProposalArmsOnlyThatPath() {
        var gateway = connected()
        let effects = gateway.handle(.received(.proposeMode(ModeProposal(id: 4, mode: .auto, transport: .peerWiFi))), now: 1)
        XCTAssertEqual(effects, [.armData(.peerWiFi), .send(.modeDecision(ModeDecision(proposalID: 4, accepted: true)))])
        XCTAssertEqual(gateway.handle(.dataLinkBound(.bluetooth), now: 2), [.closeData(.bluetooth)])
        XCTAssertEqual(gateway.handle(.dataLinkBound(.peerWiFi), now: 2), [])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    func testRefusesProposalsOutsideModeOrCapability() {
        var gateway = connected(transports: [.peerWiFi, .usb])
        XCTAssertEqual(decision(gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .usb))), now: 1))?.accepted, false)
        XCTAssertEqual(decision(gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .bluetoothOnly, transport: .bluetooth))), now: 1))?.accepted, false)
        XCTAssertEqual(decision(gateway.handle(.received(.proposeMode(ModeProposal(id: 3, mode: .usbOnly, transport: .usb))), now: 1))?.accepted, false, "no cable")
        _ = gateway.handle(.usbAttachment(true), now: 2)
        XCTAssertEqual(decision(gateway.handle(.received(.proposeMode(ModeProposal(id: 4, mode: .usbOnly, transport: .usb))), now: 2))?.accepted, true)
        XCTAssertNil(gateway.active)
    }

    func testMakeBeforeBreakMigration() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .bluetooth))), now: 10)
        XCTAssertEqual(gateway.active, .peerWiFi)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.bluetooth), now: 11), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .serving(mac, .bluetooth))
    }

    func testCellularChangesAreReportedOverControl() {
        var gateway = connected()
        XCTAssertEqual(gateway.handle(.cellularChanged(false), now: 1), [.send(.gatewayStatus(GatewayStatus(cellularAvailable: false)))])
        XCTAssertEqual(gateway.handle(.cellularChanged(false), now: 2), [])
    }

    func testControlLossBoundsLiveDataAndAnotherClientCannotTakeOver() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gateway.handle(.controlLost, now: 5), [.wake(at: 35)])
        XCTAssertEqual(gateway.status, .controlRecovering(mac))
        _ = gateway.handle(.controlConnected, now: 6)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(other), now: 6), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertNil(gateway.active)
    }

    func testLiveDataClosesAfterGrace() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        _ = gateway.handle(.controlLost, now: 5)
        XCTAssertEqual(gateway.handle(.tick, now: 34), [])
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertEqual(gateway.status, .waitingForClient)
    }

    func testSameClientRecoversWithinGrace() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        _ = gateway.handle(.controlLost, now: 5)
        _ = gateway.handle(.controlConnected, now: 8)
        _ = gateway.handle(.clientAuthenticated(mac), now: 8)
        XCTAssertEqual(gateway.handle(.tick, now: 100), [])
        XCTAssertEqual(gateway.status, .serving(mac, .peerWiFi))
    }

    func testRevocationClosesClientImmediately() {
        var gateway = connected()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gateway.handle(.clientRevoked(mac), now: 2), [.closeData(.peerWiFi), .disconnectControl])
        XCTAssertFalse(gateway.pairedClients.contains(mac))
        _ = gateway.handle(.controlConnected, now: 3)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 3), [])
    }

    func testCableRemovalClosesUSBPath() {
        var gateway = connected()
        _ = gateway.handle(.usbAttachment(true), now: 0)
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .usbOnly, transport: .usb))), now: 1)
        _ = gateway.handle(.dataLinkBound(.usb), now: 1)
        XCTAssertEqual(gateway.handle(.usbAttachment(false), now: 2), [.closeData(.usb)])
        XCTAssertEqual(gateway.status, .clientConnected(mac))
    }

    func testNewlyPairedClientCanAuthenticate() {
        var gateway = GatewayMachine(pairedClients: [], localTransports: [.peerWiFi])
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.clientAuthenticated(mac), now: 0), [])
        _ = gateway.handle(.clientPaired(mac), now: 1)
        XCTAssertFalse(gateway.handle(.clientAuthenticated(mac), now: 1).isEmpty)
        XCTAssertEqual(gateway.client, mac)
    }

    func testControlWhenStoppedIsRefused() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: [.peerWiFi])
        XCTAssertEqual(gateway.handle(.controlConnected, now: 0), [.disconnectControl])
    }
}
