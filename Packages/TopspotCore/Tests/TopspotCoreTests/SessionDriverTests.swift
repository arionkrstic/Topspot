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

    // MARK: - Through the transport coordinator (D13)

    private func makeCoordinatedDriver(_ control: FakeControl, _ data: FakeData, _ scheduler: FakeScheduler,
                                       mode: DataMode = .auto) -> SessionDriver<FixedRandom> {
        SessionDriver(machine: makeMachine(mode: mode), random: FixedRandom(value: 0.5), control: control,
                      data: data, scheduler: scheduler, clock: { [unowned self] in self.now })
    }

    private func lastProposal(_ control: FakeControl) -> ModeProposal? {
        guard case .proposeMode(let proposal)? = control.sent.last else { return nil }
        return proposal
    }

    /// BLE power, control, authentication, the gateway's status and advert over encoded bytes,
    /// then the gateway accepts the first proposal and its path becomes ready.
    private func bringOnline(_ driver: SessionDriver<FixedRandom>, _ control: FakeControl) {
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(encoded(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        driver.receiveControl(encoded(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        guard let proposal = lastProposal(control) else { return XCTFail("no first proposal") }
        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
        driver.post(.dataReady(proposal.transport))
    }

    /// Application traffic measured by a real `DemandMeter`, sampled once a second, fed to
    /// the driver. Counters are cumulative bytes offered by applications.
    private struct Traffic {
        var meter = DemandMeter()
        var up: UInt64 = 0
        var down: UInt64 = 0
    }

    private func feed(_ traffic: inout Traffic, _ driver: SessionDriver<FixedRandom>, _ scheduler: FakeScheduler,
                     from start: Int, through end: Int, upPerSecond: UInt64, downPerSecond: UInt64,
                     queued: Int = 0, onSample: (TimeInterval, PolicyRecommendation) -> Void = { _, _ in }) {
        guard start <= end else { return }
        for second in start...end {
            scheduler.run(until: TimeInterval(second)) { self.now = $0 }
            traffic.up += upPerSecond
            traffic.down += downPerSecond
            let reading = DemandReading(time: now, bytesFromApps: traffic.up, bytesForApps: traffic.down,
                                        queuedBytes: queued, oldestQueuedAge: 0)
            if let measurement = traffic.meter.record(reading) {
                onSample(now, driver.observe(measurement.sample))
            }
        }
    }

    func testEventsThroughTheCoordinatorMatchTheMachineAlone() {
        let script: [(TimeInterval, SessionEvent?, ControlMessage?)] = [
            (0, .bluetoothChanged(.poweredOn), nil),
            (0, .userConnect(phone), nil),
            (0, .controlConnected(phone), nil),
            (0, .peerAuthenticated(phone), nil),
            (0, nil, .gatewayStatus(GatewayStatus(cellularAvailable: true))),
            (0, nil, .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))),
            (1, nil, .modeDecision(ModeDecision(proposalID: 1, accepted: true))),
            (2, .dataReady(.peerWiFi), nil),
            (3, .userSelectMode(.bluetoothOnly), nil),
            (4, nil, .modeDecision(ModeDecision(proposalID: 2, accepted: true))),
            (5, .dataReady(.bluetooth), nil),
            (6, .controlLost, nil),
            (9, .tick, nil),
            (9, .controlConnected(phone), nil),
            (9, .peerAuthenticated(phone), nil),
            (10, .userDisconnect, nil),
        ]
        func replay(coordinated: Bool) -> ([String], [ControlMessage], [String], [SessionStatus], [TimeInterval]) {
            now = 0
            let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
            let driver = coordinated ? makeCoordinatedDriver(control, data, scheduler) : makeDriver(control, data, scheduler)
            XCTAssertEqual(driver.coordinator != nil, coordinated)
            var statuses: [SessionStatus] = []
            driver.onStatus = { statuses.append($0) }
            for (time, event, message) in script {
                now = time
                if let event { driver.post(event) }
                if let message { driver.receiveControl(encoded(message)) }
            }
            return (control.log, control.sent, data.log, statuses, scheduler.pending.map { $0.0 })
        }
        let alone = replay(coordinated: false)
        let coordinated = replay(coordinated: true)
        XCTAssertEqual(coordinated.0, alone.0, "control adapter calls")
        XCTAssertEqual(coordinated.1, alone.1, "control messages")
        XCTAssertEqual(coordinated.2, alone.2, "data adapter calls")
        XCTAssertEqual(coordinated.3, alone.3, "statuses")
        XCTAssertEqual(coordinated.4, alone.4, "wakes")
        XCTAssertTrue(alone.2.contains("open bluetooth"), "the script exercised a transport change")
        XCTAssertEqual(alone.3.last, .stopped)
    }

    func testDemandMovesDataToBluetoothAndBackThroughEncodedControl() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeCoordinatedDriver(control, data, scheduler)
        var trace: [TraceEvent] = []
        driver.onTrace = { trace.append($0) }
        bringOnline(driver, control)
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        XCTAssertEqual(data.log, ["open peerWiFi"])
        let sentWhenOnline = control.sent.count

        // Light traffic: 2 KB/s up and 3 KB/s down offered. The first sample is at t = 1; the
        // policy needs 60 s below 10 KB/s with empty queues and 30 s on peer Wi-Fi.
        var traffic = Traffic()
        var samples: [(TimeInterval, PolicyRecommendation)] = []
        feed(&traffic, driver, scheduler, from: 0, through: 60, upPerSecond: 2_000, downPerSecond: 3_000) {
            samples.append(($0, $1))
        }
        XCTAssertEqual(samples.count, 60)
        XCTAssertTrue(samples.allSatisfy { $0.1 == .stay })
        XCTAssertEqual(control.sent.count, sentWhenOnline, "no proposal before 60 s of low demand")

        feed(&traffic, driver, scheduler, from: 61, through: 61, upPerSecond: 2_000, downPerSecond: 3_000)
        XCTAssertEqual(driver.lastRecommendation, .demote)
        guard let demotion = lastProposal(control) else { return XCTFail("no demotion proposal") }
        XCTAssertEqual(demotion.mode, .auto)
        XCTAssertEqual(demotion.transport, .bluetooth)
        XCTAssertEqual(data.log, ["open peerWiFi"], "nothing opens before the gateway accepts")
        XCTAssertEqual(driver.status, .online(.peerWiFi), "peer Wi-Fi keeps carrying data meanwhile")

        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: demotion.id, accepted: true))))
        XCTAssertEqual(data.log, ["open peerWiFi", "open bluetooth"])
        driver.post(.dataReady(.bluetooth))
        XCTAssertEqual(data.log, ["open peerWiFi", "open bluetooth", "close peerWiFi"], "make before break")
        XCTAssertEqual(driver.status, .online(.bluetooth))
        let sentOnBluetooth = control.sent.count

        // Heavy upload: 50 KB/s offered from t = 62. Promotion needs 3 s above 30 KB/s.
        samples = []
        feed(&traffic, driver, scheduler, from: 62, through: 64, upPerSecond: 50_000, downPerSecond: 0) {
            samples.append(($0, $1))
        }
        XCTAssertEqual(samples.map { $0.0 }, [62, 63, 64])
        XCTAssertTrue(samples.allSatisfy { $0.1 == .stay })
        XCTAssertEqual(control.sent.count, sentOnBluetooth)

        feed(&traffic, driver, scheduler, from: 65, through: 65, upPerSecond: 50_000, downPerSecond: 0)
        XCTAssertEqual(driver.lastRecommendation, .promote(.sustainedDemand))
        guard let promotion = lastProposal(control) else { return XCTFail("no promotion proposal") }
        XCTAssertEqual(promotion.transport, .peerWiFi)
        XCTAssertEqual(driver.status, .online(.bluetooth), "BLE keeps carrying data until peer Wi-Fi is ready")

        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: promotion.id, accepted: true))))
        driver.post(.dataReady(.peerWiFi))
        XCTAssertEqual(data.log.suffix(2), ["open peerWiFi", "close bluetooth"])
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        XCTAssertEqual(driver.coordinator?.activationCount, 3)

        let moves = trace.filter {
            switch $0 {
            case .proposal, .decision: return true
            default: return false
            }
        }
        XCTAssertEqual(moves, [.proposal(.auto, .peerWiFi), .decision(accepted: true),
                               .proposal(.auto, .bluetooth), .decision(accepted: true),
                               .proposal(.auto, .peerWiFi), .decision(accepted: true)])
        XCTAssertEqual(trace.first, .bluetooth(.poweredOn))
        XCTAssertTrue(trace.contains(.cellular(true)))
        XCTAssertEqual(trace.filter { $0 == .dataLinkReady(.peerWiFi) }.count, 2)
    }

    func testBacklogPromotesOnTheFirstSample() {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeCoordinatedDriver(control, data, scheduler, mode: .bluetoothOnly)
        bringOnline(driver, control)
        XCTAssertEqual(driver.status, .online(.bluetooth))
        driver.post(.userSelectMode(.auto))
        XCTAssertEqual(driver.status, .online(.bluetooth), "Auto keeps the agreed path")

        var traffic = Traffic()
        var samples: [(TimeInterval, PolicyRecommendation)] = []
        feed(&traffic, driver, scheduler, from: 1, through: 2, upPerSecond: 20_000, downPerSecond: 0,
            queued: 70_000) { samples.append(($0, $1)) }
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.1, .promote(.queueBacklog))
        XCTAssertEqual(lastProposal(control)?.transport, .peerWiFi)
    }

    func testDemandMovesNothingInAManualModeOrWithoutACoordinator() {
        for coordinated in [true, false] {
            now = 0
            let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
            let driver = coordinated ? makeCoordinatedDriver(control, data, scheduler, mode: .peerWiFiOnly)
                                     : makeDriver(control, data, scheduler)
            bringOnline(driver, control)
            XCTAssertEqual(driver.status, .online(.peerWiFi))
            let sent = control.sent.count
            var traffic = Traffic()
            feed(&traffic, driver, scheduler, from: 1, through: 100, upPerSecond: 100, downPerSecond: 100)
            XCTAssertEqual(control.sent.count, sent, coordinated ? "manual mode" : "machine alone")
            XCTAssertEqual(data.log, ["open peerWiFi"])
            XCTAssertEqual(driver.status, .online(.peerWiFi))
        }
    }
}
