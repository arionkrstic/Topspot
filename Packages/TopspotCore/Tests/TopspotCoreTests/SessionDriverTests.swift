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
        SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5), control: control, data: data,
                      scheduler: scheduler, clock: { [unowned self] in self.now })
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

    /// The driver's adapter calls, control messages, statuses and wakes are exactly what a bare
    /// `SessionMachine` asks for on the same script: going through the coordinator adds nothing
    /// to events. (Until 2026-12-19 this compared against the driver's machine-only path, which
    /// existed only for non-system random sources and is gone; the bare machine is the same
    /// reference without that path.)
    func testEventsThroughTheDriverMatchTheMachineAlone() {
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
        now = 0
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeDriver(control, data, scheduler)
        var statuses: [SessionStatus] = []
        driver.onStatus = { statuses.append($0) }

        var machine = makeMachine()
        var controlCalls: [String] = []
        var sent: [ControlMessage] = []
        var dataCalls: [String] = []
        var machineStatuses: [SessionStatus] = []
        var wakes: [TimeInterval] = []
        func expect(_ effects: [SessionEffect]) {
            for effect in effects {
                switch effect {
                case .connectControl(let peer): controlCalls.append("connect \(peer)")
                case .authenticate(let peer): controlCalls.append("authenticate \(peer)")
                case .disconnectControl: controlCalls.append("disconnect")
                case .send(let message): sent.append(message)
                case .openData(let kind): dataCalls.append("open \(kind.rawValue)")
                case .closeData(let kind): dataCalls.append("close \(kind.rawValue)")
                case .wake(let time): wakes.append(time)
                }
            }
            if machine.status != machineStatuses.last { machineStatuses.append(machine.status) }
        }

        for (time, event, message) in script {
            now = time
            if let event {
                driver.post(event)
                expect(machine.handle(event, now: time))
            }
            if let message {
                let bytes = encoded(message)
                driver.receiveControl(bytes)
                expect(machine.handle(.received(try! ControlCodec.decode(bytes)), now: time))
            }
        }
        XCTAssertEqual(control.log, controlCalls, "control adapter calls")
        XCTAssertEqual(control.sent, sent, "control messages")
        XCTAssertEqual(data.log, dataCalls, "data adapter calls")
        XCTAssertEqual(statuses, machineStatuses, "statuses")
        XCTAssertEqual(scheduler.pending.map { $0.0 }, wakes, "wakes")
        XCTAssertTrue(dataCalls.contains("open bluetooth"), "the script exercised a transport change")
        XCTAssertEqual(statuses.last, .stopped)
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
        XCTAssertEqual(driver.coordinator.activationCount, 3)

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

    /// Was `testDemandMovesNothingInAManualModeOrWithoutACoordinator`; the driver no longer
    /// has a mode without a coordinator, so only the manual-mode half remains.
    func testDemandMovesNothingInAManualMode() {
        now = 0
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = makeCoordinatedDriver(control, data, scheduler, mode: .peerWiFiOnly)
        bringOnline(driver, control)
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        let sent = control.sent.count
        var traffic = Traffic()
        feed(&traffic, driver, scheduler, from: 1, through: 100, upPerSecond: 100, downPerSecond: 100)
        XCTAssertEqual(control.sent.count, sent, "manual mode")
        XCTAssertEqual(data.log, ["open peerWiFi"])
        XCTAssertEqual(driver.status, .online(.peerWiFi))
    }

    // MARK: - Gateway demand and BLE control round trips (D16)

    /// BLE in Auto with peer Wi-Fi available: starts in Bluetooth only, then the user picks Auto.
    private func onBluetoothInAuto(_ control: FakeControl, _ data: FakeData,
                                   _ scheduler: FakeScheduler) -> SessionDriver<FixedRandom> {
        let driver = makeCoordinatedDriver(control, data, scheduler, mode: .bluetoothOnly)
        bringOnline(driver, control)
        driver.post(.userSelectMode(.auto))
        XCTAssertEqual(driver.status, .online(.bluetooth))
        return driver
    }

    private func pings(_ control: FakeControl) -> [ControlPing] {
        control.sent.compactMap { message in
            if case .ping(let ping) = message { return ping }
            return nil
        }
    }

    /// A heavy download that BLE delivers at 5 KB/s. The real `GatewayDemand` helper produces
    /// the iPhone's reports, which cross as encoded control bytes; the driver's `record` merges
    /// them, so the policy sees 60 KB/s and promotes after 3 s. When reports stop, the latest
    /// goes stale after 3 s and the Mac's own counters take over again.
    func testGatewayReportsOverControlRevealADownloadTheMacCannotSee() throws {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = onBluetoothInAuto(control, data, scheduler)
        let proposalsBefore = control.sent.filter { if case .proposeMode = $0 { return true } else { return false } }.count
        var reporter = GatewayDemand()
        func gateway(at time: TimeInterval, internet: UInt64) {
            guard let report = reporter.next(GatewayDemandReading(time: time, bytesFromInternet: internet,
                                                                  queuedBytes: 20_000, oldestQueuedAge: 0.2)) else { return }
            now = time
            driver.receiveControl(encoded(.gatewayDemand(report)))
        }
        var measurements: [DemandMeasurement] = []
        func mac(at time: TimeInterval, delivered: UInt64) {
            now = time
            if let m = driver.record(DemandReading(time: time, bytesFromApps: 0, bytesForApps: delivered)) {
                measurements.append(m)
            }
        }

        gateway(at: 0.5, internet: 0)            // baseline report: no rate yet
        mac(at: 1, delivered: 0)                 // the meter's baseline
        for second in 1...4 {
            gateway(at: Double(second) + 0.5, internet: UInt64(second) * 60_000)
            mac(at: Double(second) + 1, delivered: UInt64(second) * 5_000)
        }
        XCTAssertEqual(measurements.map { $0.sample.time }, [2, 3, 4, 5])
        for m in measurements {
            XCTAssertTrue(m.includesGatewayReport)
            XCTAssertEqual(m.downlinkBytesPerSecond, 60_000, accuracy: 1e-6, "the gateway's Internet-side rate")
            XCTAssertEqual(m.sample.queuedBytes, 20_000, "the gateway's queue toward the Mac")
            XCTAssertEqual(m.sample.interactiveLatency ?? 0, 0.2, accuracy: 1e-9)
        }
        XCTAssertEqual(driver.lastRecommendation, .promote(.sustainedDemand), "above 30 KB/s from t = 2 to 5")
        XCTAssertEqual(lastProposal(control)?.transport, .peerWiFi)
        let proposalsAfter = control.sent.filter { if case .proposeMode = $0 { return true } else { return false } }.count
        XCTAssertEqual(proposalsAfter, proposalsBefore + 1)

        // The iPhone falls silent (suspended, say). Its last report was received at 4.5.
        measurements = []
        for second in 6...8 { mac(at: Double(second), delivered: UInt64(second - 1) * 5_000) }
        XCTAssertEqual(measurements.map(\.includesGatewayReport), [true, true, false], "stale after 3 s")
        let stale = try XCTUnwrap(measurements.last)
        XCTAssertEqual(stale.downlinkBytesPerSecond, 5_000, accuracy: 1e-9, "the Mac's own counter again")
        XCTAssertEqual(stale.sample.queuedBytes, 0)
    }

    /// A ping goes out over BLE control while BLE carries flowing data in Auto; the pong's round
    /// trip becomes the next sample's interactive latency, which promotes when above 0.5 s.
    func testControlRoundTripBecomesInteractiveLatencyOnBluetooth() throws {
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = onBluetoothInAuto(control, data, scheduler)
        func mac(at time: TimeInterval, up: UInt64) -> DemandMeasurement? {
            now = time
            return driver.record(DemandReading(time: time, bytesFromApps: up, bytesForApps: 0))
        }
        XCTAssertNil(mac(at: 1, up: 0))
        XCTAssertTrue(pings(control).isEmpty)
        _ = try XCTUnwrap(mac(at: 2, up: 1_000))
        let ping = try XCTUnwrap(pings(control).first, "data flows on BLE: probe control")
        XCTAssertEqual(control.sent.last, .ping(ping))

        now = 2.8
        driver.receiveControl(encoded(.pong(ControlPing(id: ping.id &+ 7))))
        XCTAssertNil(driver.coordinator.lastControlRoundTrip, "an answer to no ping counts for nothing")
        driver.receiveControl(encoded(.pong(ping)))
        XCTAssertEqual(try XCTUnwrap(driver.coordinator.lastControlRoundTrip), 0.8, accuracy: 1e-9)

        let next = try XCTUnwrap(mac(at: 3, up: 2_000))
        XCTAssertEqual(try XCTUnwrap(next.sample.interactiveLatency), 0.8, accuracy: 1e-9)
        XCTAssertEqual(driver.lastRecommendation, .promote(.interactiveLatency))
        XCTAssertEqual(lastProposal(control)?.transport, .peerWiFi)

        for second in 4...6 { _ = mac(at: Double(second), up: UInt64(second) * 1_000) }
        XCTAssertEqual(pings(control).count, 1, "at most one ping every 5 s")
        _ = mac(at: 7, up: 7_000)
        XCTAssertEqual(pings(control).count, 2)
    }
}
