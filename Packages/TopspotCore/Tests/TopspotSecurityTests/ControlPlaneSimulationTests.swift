import Foundation
import XCTest
import TopspotCore
import TopspotSecurity

/// Runs the real client driver and gateway machine against each other through the
/// real encrypted control channel and BLE framing at the minimum 20-byte write size.
/// Simulated transport only: no radio, timing or lifecycle behavior is exercised.
private final class ControlPlane {
    struct Jitterless: RandomSource { mutating func nextUnit() -> Double { 0.5 } }

    final class ClientLink: ControlLinkAdapter, DataPathAdapter, WakeScheduler {
        unowned let plane: ControlPlane
        var secure: SecureControlInitiator?
        var opened: [TransportKind] = []
        var closed: [TransportKind] = []
        var connectRequests = 0
        init(plane: ControlPlane) { self.plane = plane }
        func connectControl(to peer: PeerID) { connectRequests += 1 }
        func authenticate(_ peer: PeerID) {
            secure = try! SecureControlInitiator(identity: plane.macIdentity, peerPublicKey: plane.phoneIdentity.publicKey)
            plane.toGateway(try! secure!.start())
        }
        func disconnectControl() { secure = nil }
        func sendControl(_ bytes: Data) -> Bool {
            guard secure?.isEstablished == true, let sealed = try? secure!.seal(bytes) else { return false }
            plane.toGateway(sealed)
            return true
        }
        func openData(_ kind: TransportKind) { opened.append(kind) }
        func closeData(_ kind: TransportKind) { closed.append(kind) }
        func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {}
    }

    let macIdentity = DeviceIdentity()
    let phoneIdentity = DeviceIdentity()
    var pairedOnPhone: [Data]
    lazy var client = ClientLink(plane: self)
    lazy var driver = SessionDriver(machine: SessionMachine(pairedPeers: [phoneIdentity.peerID],
                                                            localTransports: [.bluetooth, .peerWiFi],
                                                            random: Jitterless()),
                                    control: client, data: client, scheduler: client, clock: { 0 })
    var gateway: GatewayMachine
    var gatewaySecure: SecureControlResponder
    var gatewayArmed: [TransportKind] = []
    var gatewayErrors: [Error] = []

    private var towardGateway = BLEOutbox(maximumWriteLength: 20, dataByteLimit: 1 << 20, controlByteLimit: 1 << 20)
    private var towardClient = BLEOutbox(maximumWriteLength: 20, dataByteLimit: 1 << 20, controlByteLimit: 1 << 20)
    private var gatewayReassembler = BLEReassembler()
    private var clientReassembler = BLEReassembler()
    private(set) var fragmentsCarried = 0

    init(pairMac: Bool = true) {
        pairedOnPhone = []
        gateway = GatewayMachine(pairedClients: [], localTransports: [.bluetooth, .peerWiFi])
        gatewaySecure = SecureControlResponder(identity: phoneIdentity, pairedPublicKeys: [])
        if pairMac { pairedOnPhone = [macIdentity.publicKey] }
        let clients: Set<PeerID> = pairMac ? [macIdentity.peerID] : []
        gateway = GatewayMachine(pairedClients: clients, localTransports: [.bluetooth, .peerWiFi])
        gatewaySecure = SecureControlResponder(identity: phoneIdentity, pairedPublicKeys: pairedOnPhone)
    }

    func toGateway(_ message: Data) { try! towardGateway.enqueue(message, on: .control) }
    func toClient(_ message: Data) { try! towardClient.enqueue(message, on: .control) }

    /// Delivers fragments both ways until nothing is in flight.
    func settle() {
        var progress = true
        while progress {
            progress = false
            while let fragment = towardGateway.next() {
                progress = true
                fragmentsCarried += 1
                if case let (_, message)? = try! gatewayReassembler.accept(fragment, now: 0) { gatewayReceived(message) }
            }
            while let fragment = towardClient.next() {
                progress = true
                fragmentsCarried += 1
                if case let (_, message)? = try! clientReassembler.accept(fragment, now: 0) { clientReceived(message) }
            }
        }
    }

    private func clientReceived(_ message: Data) {
        guard var secure = client.secure else { return }
        let wasEstablished = secure.isEstablished
        let plaintext = try? secure.receive(message)
        client.secure = secure
        if !wasEstablished {
            driver.post(secure.isEstablished ? .peerAuthenticated(phoneIdentity.peerID)
                                             : .peerAuthenticationFailed(phoneIdentity.peerID))
        } else if let plaintext = plaintext ?? nil {
            driver.receiveControl(plaintext)
        }
    }

    private func gatewayReceived(_ message: Data) {
        do {
            switch try gatewaySecure.receive(message) {
            case .reply(let reply):
                toClient(reply)
                apply(gateway.handle(.clientAuthenticated(gatewaySecure.peer!), now: 0))
            case .control(let plaintext):
                apply(gateway.handle(.received(try ControlCodec.decode(plaintext)), now: 0))
            }
        } catch {
            gatewayErrors.append(error)
        }
    }

    func apply(_ effects: [GatewayEffect]) {
        for effect in effects {
            switch effect {
            case .send(let message):
                toClient(try! gatewaySecure.seal(try! ControlCodec.encode(message)))
            case .armData(let kind):
                gatewayArmed.append(kind)
            default:
                break
            }
        }
    }
}

final class ControlPlaneSimulationTests: XCTestCase {
    func testPairedDevicesNegotiatePeerWiFiOverEncryptedFramedControl() {
        let plane = ControlPlane()
        plane.apply(plane.gateway.handle(.userStart, now: 0))
        _ = plane.gateway.handle(.cellularChanged(true), now: 0)
        plane.driver.post(.bluetoothChanged(.poweredOn))
        plane.driver.post(.userConnect(plane.phoneIdentity.peerID))
        XCTAssertEqual(plane.client.connectRequests, 1)

        _ = plane.gateway.handle(.controlConnected, now: 0)
        plane.driver.post(.controlConnected(plane.phoneIdentity.peerID))
        plane.settle()

        XCTAssertTrue(plane.gatewayErrors.isEmpty, "\(plane.gatewayErrors)")
        XCTAssertEqual(plane.gateway.client, plane.macIdentity.peerID)
        XCTAssertEqual(plane.gatewayArmed, [.peerWiFi])
        XCTAssertEqual(plane.client.opened, [.peerWiFi], "client opens only the path the gateway accepted")
        XCTAssertEqual(plane.driver.status, .establishingData(.peerWiFi))
        XCTAssertGreaterThan(plane.fragmentsCarried, 10, "messages crossed as 20-byte fragments")

        // The data adapters would now bind the Wi-Fi path to this session (S1/W1).
        _ = plane.gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        plane.driver.post(.dataReady(.peerWiFi))
        XCTAssertEqual(plane.driver.status, .online(.peerWiFi))
        XCTAssertEqual(plane.gateway.status, .serving(plane.macIdentity.peerID, .peerWiFi))
    }

    func testUnpairedMacGetsNoAnswerAndNoDataPath() {
        let plane = ControlPlane(pairMac: false)
        plane.apply(plane.gateway.handle(.userStart, now: 0))
        plane.driver.post(.bluetoothChanged(.poweredOn))
        plane.driver.post(.userConnect(plane.phoneIdentity.peerID))
        _ = plane.gateway.handle(.controlConnected, now: 0)
        plane.driver.post(.controlConnected(plane.phoneIdentity.peerID))
        plane.settle()

        XCTAssertEqual(plane.gatewayErrors.count, 1)
        XCTAssertNil(plane.gateway.client)
        XCTAssertTrue(plane.gatewayArmed.isEmpty)
        XCTAssertTrue(plane.client.opened.isEmpty)
        XCTAssertFalse(plane.driver.status.hasInternet)
    }
}
