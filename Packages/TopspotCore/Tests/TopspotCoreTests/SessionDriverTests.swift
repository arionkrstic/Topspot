import Foundation
import XCTest
import TopspotCore

private final class FakeControl: ControlLinkAdapter {
    var log: [String] = []
    var sent: [ControlMessage] = []
    var accepting = true
    func connectControl(to peer: PeerID) { log.append("connect \(peer)") }
    func authenticate(_ peer: PeerID) { log.append("authenticate \(peer)") }
    func disconnectControl() { log.append("disconnect") }
    func sendControl(_ bytes: Data) -> Bool {
        guard accepting else { return false }
        sent.append(try! ControlCodec.decode(bytes))
        return true
    }
}

private final class FakeData: DataPathAdapter {
    var log: [String] = []
    func openData(_ kind: TransportKind) { log.append("open \(kind.rawValue)") }
    func closeData(_ kind: TransportKind) { log.append("close \(kind.rawValue)") }
}

private final class FakeScheduler: WakeScheduler {
    var pending: [(TimeInterval, () -> Void)] = []
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) { pending.append((time, fire)) }
    /// Fires everything due by `time`, in time order.
    func run(until time: TimeInterval, setClock: (TimeInterval) -> Void) {
        while let index = pending.indices.filter({ pending[$0].0 <= time }).min(by: { pending[$0].0 < pending[$1].0 }) {
            let (at, fire) = pending.remove(at: index)
            setClock(at)
            fire()
        }
        setClock(time)
    }
}

final class SessionDriverTests: XCTestCase {
    private var now: TimeInterval = 0

    private func makeDriver(_ control: FakeControl, _ data: FakeData, _ scheduler: FakeScheduler) -> SessionDriver<FixedRandom> {
        SessionDriver(machine: makeMachine(), control: control, data: data, scheduler: scheduler, clock: { [unowned self] in self.now })
    }

    private func encoded(_ message: ControlMessage) -> Data { try! ControlCodec.encode(message) }

    func testEndToEndNegotiationThroughEncodedControlBytes() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeDriver(control, data, scheduler)
        var statuses: [SessionStatus] = []
        driver.onStatus = { statuses.append($0) }

        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(control.log, ["connect phone-A", "authenticate phone-A"])
        XCTAssertEqual(control.sent.count, 2, "capabilities and settings")

        driver.receiveControl(encoded(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        driver.receiveControl(encoded(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        guard case .proposeMode(let proposal)? = control.sent.last else { return XCTFail("no proposal sent") }
        XCTAssertEqual(proposal.transport, .peerWiFi)
        XCTAssertTrue(data.log.isEmpty, "nothing opens before the gateway accepts")

        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
        XCTAssertEqual(data.log, ["open peerWiFi"])
        driver.post(.dataReady(.peerWiFi))
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        XCTAssertEqual(statuses.last, .online(.peerWiFi))
        XCTAssertTrue(statuses.contains(.controlConnected))
        XCTAssertFalse(statuses.dropLast().contains { $0.hasInternet }, "no Internet status before the data path is ready")
    }

    func testMalformedControlBytesEndTheControlLink() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeDriver(control, data, scheduler)
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(Data([1, 0x7b]))
        XCTAssertEqual(control.log.last, "disconnect")
        XCTAssertFalse(driver.machine.controlUp)
        XCTAssertFalse(scheduler.pending.isEmpty, "bounded recovery is scheduled")
    }

    func testUnsendableControlMessageIsTreatedAsLoss() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeDriver(control, data, scheduler)
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        control.accepting = false
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(control.log.last, "disconnect")
        XCTAssertFalse(driver.machine.authorized)
    }

    func testRecoveryWakesReconnectThroughScheduler() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeDriver(control, data, scheduler)
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        now = 10
        driver.post(.controlLost)
        scheduler.run(until: 12) { self.now = $0 }
        XCTAssertEqual(control.log.filter { $0.hasPrefix("connect") }.count, 2)
    }
}
