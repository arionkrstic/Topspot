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
    /// The Mac's monotonic clock; the simulation moves it by hand.
    var now: TimeInterval = 0
    /// Always coordinated: the driver has no machine-only path, so a non-system random source
    /// is passed explicitly (until 2026-12-19 this used the old initializer, which silently ran
    /// the machine without a coordinator for any source but `SystemRandomSource`).
    lazy var driver = SessionDriver(machine: SessionMachine(pairedPeers: [phoneIdentity.peerID],
                                                            localTransports: [.bluetooth, .peerWiFi],
                                                            random: Jitterless()),
                                    random: Jitterless(),
                                    control: client, data: client, scheduler: client, clock: { [unowned self] in self.now })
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
                let message = try ControlCodec.decode(plaintext)
                gatewayReceived.append(message)
                apply(gateway.handle(.received(message), now: now))
            }
        } catch {
            gatewayErrors.append(error)
        }
    }

    private(set) var gatewaySent: [ControlMessage] = []
    private(set) var gatewayReceived: [ControlMessage] = []

    func apply(_ effects: [GatewayEffect]) {
        for effect in effects {
            switch effect {
            case .send(let message):
                gatewaySent.append(message)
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

    /// On BLE in Auto, the gateway's demand reports and the Mac's BLE control pings cross the
    /// encrypted control channel in 20-byte fragments: the report reaches the Mac's meter and
    /// the pong's round trip becomes interactive latency.
    func testGatewayDemandAndControlPingsCrossEncryptedFramedControl() throws {
        let plane = ControlPlane()
        plane.apply(plane.gateway.handle(.userStart, now: 0))
        _ = plane.gateway.handle(.cellularChanged(true), now: 0)
        plane.driver.post(.bluetoothChanged(.poweredOn))
        plane.driver.post(.userSelectMode(.bluetoothOnly))
        plane.driver.post(.userConnect(plane.phoneIdentity.peerID))
        _ = plane.gateway.handle(.controlConnected, now: 0)
        plane.driver.post(.controlConnected(plane.phoneIdentity.peerID))
        plane.settle()
        XCTAssertTrue(plane.gatewayErrors.isEmpty, "\(plane.gatewayErrors)")
        XCTAssertEqual(plane.gateway.clientFeatures, .supported, "the Mac advertised its features over control")
        XCTAssertEqual(plane.driver.machine.peerFeatures, ControlFeatures.supported)
        XCTAssertEqual(plane.client.opened, [.bluetooth])
        _ = plane.gateway.handle(.dataLinkBound(.bluetooth), now: 0)
        plane.driver.post(.dataReady(.bluetooth))
        plane.driver.post(.userSelectMode(.auto))
        plane.settle()
        XCTAssertEqual(plane.driver.status, .online(.bluetooth))

        // The iPhone samples its counters; the gateway machine sends a report to its client.
        plane.apply(plane.gateway.handle(.demandSampled(GatewayDemandReading(time: 10, bytesFromInternet: 0)), now: 10))
        plane.settle()
        plane.apply(plane.gateway.handle(.demandSampled(GatewayDemandReading(time: 11, bytesFromInternet: 8_000,
                                                                             queuedBytes: 3_000, oldestQueuedAge: 0.1)),
                                         now: 11))
        plane.settle()
        XCTAssertEqual(plane.driver.coordinator.meter.gatewayReports, 2)

        // The Mac samples; data flows on BLE, so a ping goes out and the gateway answers.
        plane.now = 1
        XCTAssertNil(plane.driver.record(DemandReading(time: 1, bytesFromApps: 0, bytesForApps: 0)))
        plane.now = 2
        let first = try XCTUnwrap(plane.driver.record(DemandReading(time: 2, bytesFromApps: 500, bytesForApps: 2_000)))
        XCTAssertTrue(first.includesGatewayReport)
        XCTAssertEqual(first.sample.queuedBytes, 3_000)
        XCTAssertEqual(first.downlinkBytesPerSecond, 8_000, accuracy: 1e-9, "the gateway's rate, not the Mac's 2 000")
        plane.now = 2.25  // the round trip completes a quarter of a second later
        plane.settle()
        guard case .ping(let ping)? = plane.gatewayReceived.last else {
            return XCTFail("no ping reached the gateway")
        }
        XCTAssertEqual(plane.gatewaySent.last, .pong(ping))
        XCTAssertEqual(try XCTUnwrap(plane.driver.coordinator.lastControlRoundTrip), 0.25, accuracy: 1e-9)
        plane.now = 3
        let next = try XCTUnwrap(plane.driver.record(DemandReading(time: 3, bytesFromApps: 1_000, bytesForApps: 4_000)))
        XCTAssertEqual(try XCTUnwrap(next.sample.interactiveLatency), 0.25, accuracy: 1e-9)
        XCTAssertTrue(plane.gatewayErrors.isEmpty, "\(plane.gatewayErrors)")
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
