import Foundation
import XCTest
import TopspotCore

// MARK: - GatewayDriver (R7 on the iPhone, docs/GATEWAY-DRIVER.md)
//
// The iPhone app called `gateway.handle(event, now:)` and ran the effects in its own `apply`
// loop, and its effect handlers handed the machine new events from inside that loop (an arm that
// cannot start reports the path closed, dropping control ends a pairing). `GatewayDriver` runs
// each event to completion instead. These tests show that it gives exactly the machine's effects,
// wakes and deadline traces when nothing calls back in, and that an event posted from inside a
// callback is handled after the current pass, in order, with nothing lost. Logic only; no radio.

/// One thing the fake app saw, in the order it saw it.
private enum GatewayDriverLogEntry: Equatable {
    case trace(TraceEvent)
    case pass([GatewayEffect])
    case wake(TimeInterval)
    case status(GatewaySessionStatus)
    case then(String)
}

/// A fake iPhone app: wake scheduler and every driver callback, logged in one list, with hooks
/// that post back into the driver from inside an effect or a trace, as the app does.
private final class GatewayDriverApp: WakeScheduler {
    var log: [GatewayDriverLogEntry] = []
    var fires: [(time: TimeInterval, fire: () -> Void)] = []
    /// Fires each wake from inside `schedule`, as a timer whose time has already passed might.
    var fireAtOnce = false
    /// Runs for each effect of a pass, inside `onEffects`.
    var onEffect: (GatewayEffect) -> Void = { _ in }
    /// Runs for each trace, inside `onTrace`.
    var onTraced: (TraceEvent) -> Void = { _ in }

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        log.append(.wake(time))
        if fireAtOnce { fire() } else { fires.append((time: time, fire: fire)) }
    }

    var wakes: [TimeInterval] {
        log.compactMap { entry in
            if case .wake(let time) = entry { return time }
            return nil
        }
    }

    /// The log without status entries, for comparing with a bare machine, which reports none.
    var withoutStatus: [GatewayDriverLogEntry] {
        log.filter { entry in
            if case .status = entry { return false }
            return true
        }
    }
}

/// What a test compares between two machines.
private struct GatewayDriverState: Equatable {
    let status: GatewaySessionStatus
    let client: PeerID?
    let armed: TransportKind?
    let active: TransportKind?
    let scheduledWake: TimeInterval?
    let setupTimeouts: Int
    let authenticationTimeouts: Int
    let paired: Set<PeerID>
    let sampleInterval: TimeInterval

    init(_ machine: GatewayMachine) {
        status = machine.status
        client = machine.client
        armed = machine.armed
        active = machine.active
        scheduledWake = machine.scheduledWake
        setupTimeouts = machine.dataSetupTimeouts
        authenticationTimeouts = machine.authenticationTimeouts
        paired = machine.pairedClients
        sampleInterval = machine.recommendedSampleInterval
    }
}

private func gatewayDriverMachine() -> GatewayMachine {
    GatewayMachine(pairedClients: [mac, otherMac], localTransports: everything)
}

private func gatewayDriverAccepted(_ id: UInt32) -> GatewayEffect {
    .send(.modeDecision(ModeDecision(proposalID: id, accepted: true)))
}

/// Started, cable attached, control up, cellular on, `mac` authenticated with `features`.
private func gatewayDriverConnectSteps(at time: TimeInterval = 0,
                                       features: ControlFeatures = []) -> [(TimeInterval, GatewayEvent)] {
    [(time, .userStart), (time, .usbAttachment(true)), (time, .controlConnected), (time, .cellularChanged(true)),
     (time, .clientAuthenticated(mac)),
     (time, .received(.capabilities(CapabilityAdvert(dataTransports: everything, features: features))))]
}

/// `gatewayDriverConnectSteps`, then serving `mac` over peer Wi-Fi from proposal 1, all at `time`.
private func gatewayDriverServingSteps(at time: TimeInterval) -> [(TimeInterval, GatewayEvent)] {
    var steps = gatewayDriverConnectSteps(at: time)
    steps.append((time, propose(1, .auto, .peerWiFi)))
    steps.append((time, .dataLinkBound(.peerWiFi)))
    return steps
}

/// The app's loop before the driver, with nothing calling back in: each event handled at its
/// time, the deadline traces its tick closure recorded, the effects without the wake, then the
/// wake.
private func gatewayDriverReference(_ start: GatewayMachine,
                                    _ steps: [(TimeInterval, GatewayEvent)]) -> (log: [GatewayDriverLogEntry], machine: GatewayMachine) {
    var machine = start
    var log: [GatewayDriverLogEntry] = []
    for (time, event) in steps {
        let missed = machine.dataSetupTimeouts
        let unauthenticated = machine.authenticationTimeouts
        let effects = machine.handle(event, now: time)
        if event == .tick {
            if machine.dataSetupTimeouts != missed, let kind = machine.lastDataSetupTimeout {
                log.append(.trace(.dataLinkFailed(kind)))
            }
            if machine.authenticationTimeouts != unauthenticated { log.append(.trace(.controlTimeout(.authentication))) }
        }
        log.append(.pass(effects.filter { gatewayWake($0) == nil }))
        log += effects.compactMap(gatewayWake).map { GatewayDriverLogEntry.wake($0) }
    }
    return (log, machine)
}

/// The app's `apply` before the driver, when an effect handler hands the machine an event: the
/// event is handled at once, inside the pass. Returns every wake requested, in order.
private func gatewayDriverOldNestedApply(_ machine: inout GatewayMachine, _ event: GatewayEvent, now: TimeInterval,
                                         inside: (GatewayEffect) -> GatewayEvent?) -> [TimeInterval] {
    var wakes: [TimeInterval] = []
    let first = machine.handle(event, now: now)
    gatewayDriverOldApply(first, &machine, now: now, wakes: &wakes, inside: inside)
    return wakes
}

private func gatewayDriverOldApply(_ effects: [GatewayEffect], _ machine: inout GatewayMachine, now: TimeInterval,
                                   wakes: inout [TimeInterval], inside: (GatewayEffect) -> GatewayEvent?) {
    for effect in effects {
        if let time = gatewayWake(effect) { wakes.append(time) }
        guard let nested = inside(effect) else { continue }
        let more = machine.handle(nested, now: now)
        gatewayDriverOldApply(more, &machine, now: now, wakes: &wakes, inside: inside)
    }
}

final class GatewayDriverTests: XCTestCase {
    private var now: TimeInterval = 0

    private func makeGatewayDriver(_ machine: GatewayMachine = gatewayDriverMachine()) -> (GatewayDriverApp, GatewayDriver) {
        let app = GatewayDriverApp()
        let driver = GatewayDriver(machine: machine, scheduler: app, clock: { [unowned self] in self.now })
        driver.onEffects = { [unowned app] effects in
            app.log.append(.pass(effects))
            for effect in effects { app.onEffect(effect) }
        }
        driver.onTrace = { [unowned app] event in
            app.log.append(.trace(event))
            app.onTraced(event)
        }
        driver.onStatus = { [unowned app] status in app.log.append(.status(status)) }
        return (app, driver)
    }

    private func runSteps(_ driver: GatewayDriver, _ steps: [(TimeInterval, GatewayEvent)]) {
        for (time, event) in steps {
            now = time
            driver.post(event)
        }
    }

    /// The driver against the bare machine for one script, with nothing calling back in.
    private func assertDriverMatchesMachine(_ steps: [(TimeInterval, GatewayEvent)],
                                            file: StaticString = #filePath, line: UInt = #line) {
        let reference = gatewayDriverReference(gatewayDriverMachine(), steps)
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, steps)
        XCTAssertEqual(app.withoutStatus, reference.log, file: file, line: line)
        XCTAssertEqual(GatewayDriverState(driver.machine), GatewayDriverState(reference.machine), file: file, line: line)
        XCTAssertFalse(driver.isHandling, file: file, line: line)
    }

    // MARK: Same effects as the machine

    func testAuthenticateProposeBindSampleAndStopMatchTheMachine() {
        let session: [(TimeInterval, GatewayEvent)] = [
            (2, propose(1, .auto, .peerWiFi)),
            (3, .dataLinkBound(.peerWiFi)),
            (4, .demandSampled(GatewayDemandReading(time: 4, bytesFromInternet: 1_000))),
            (5, .demandSampled(GatewayDemandReading(time: 5, bytesFromInternet: 50_000, queuedBytes: 2_000, oldestQueuedAge: 0.2))),
            (5.5, .received(.ping(ControlPing(id: 7)))),
            (5.6, .received(.ping(ControlPing(id: 8)))),
            (6, .received(.settings(SessionSettings(mode: .bluetoothOnly)))),
            (6, propose(2, .bluetoothOnly, .bluetooth)),
            (7, .dataLinkBound(.bluetooth)),
            (8, .dataLinkClosed(.peerWiFi)),
            (9, propose(3, .usbOnly, .usb)),
            (9, .usbAttachment(false)),
            (10, .received(.settings(SessionSettings(mode: .auto)))),
            (11, .localTransportsChanged([.bluetooth, .peerWiFi])),
            (11, .cellularChanged(false)),
            (12, .userStop),
        ]
        let steps = gatewayDriverConnectSteps(features: [.gatewayDemand, .controlPing]) + session
        assertDriverMatchesMachine(steps)

        let (app, driver) = makeGatewayDriver()
        runSteps(driver, Array(steps.prefix(8)))
        XCTAssertEqual(driver.status, .serving(mac, .peerWiFi))
        XCTAssertTrue(app.log.contains(.pass([.armData(.peerWiFi), gatewayDriverAccepted(1)])))
        XCTAssertEqual(app.wakes, [10, 22], "authentication deadline, then the peer Wi-Fi setup deadline")
        runSteps(driver, Array(steps.dropFirst(8)))
        XCTAssertEqual(app.log.filter { $0 == .pass([.send(.pong(ControlPing(id: 7)))]) }.count, 1)
        XCTAssertTrue(app.log.contains(.pass([.send(.pong(ControlPing(id: 7)))])), "the first ping is answered")
        XCTAssertFalse(app.log.contains(.pass([.send(.pong(ControlPing(id: 8)))])), "the second is too soon")
        XCTAssertEqual(driver.status, .stopped)
    }

    func testRevokingClientsMatchesTheMachine() {
        let revocations: [(TimeInterval, GatewayEvent)] = [
            (2, .clientPaired(PeerID("mac-C"))),
            (2, .clientRevoked(otherMac)),
            (3, .clientRevoked(mac)),
            (3, .controlConnected),
            (4, .clientAuthenticated(mac)),
            (5, .clientAuthenticated(PeerID("mac-C"))),
            (6, .tick),
        ]
        assertDriverMatchesMachine(gatewayDriverServingSteps(at: 1) + revocations)
    }

    func testDeadlinesMatchTheMachineAndTraceAsTheAppDid() {
        let steps: [(TimeInterval, GatewayEvent)] = [
            (0, .userStart), (0, .controlConnected),
            (10, .tick),  // D1.6: never authenticated
            (11, .controlConnected), (12, .pairingInProgress(true)), (21, .tick),
            (30, .pairingInProgress(false)), (31, .clientAuthenticated(mac)),
            (32, propose(1, .auto, .peerWiFi)),
            (52, .tick),  // D1.5: never bound
            (53, propose(2, .auto, .bluetooth)), (60, .dataLinkBound(.bluetooth)),
            (61, .controlLost), (62, .controlConnected),
            (72, .tick),  // authentication again, inside the grace
            (91, .tick),  // the grace ends
            (92, .userStop),
        ]
        assertDriverMatchesMachine(steps)
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, steps)
        XCTAssertEqual(app.log.compactMap { entry -> TraceEvent? in
            if case .trace(let event) = entry { return event }
            return nil
        }, [.controlTimeout(.authentication), .dataLinkFailed(.peerWiFi), .controlTimeout(.authentication)])
        XCTAssertEqual(driver.machine.authenticationTimeouts, 2)
        XCTAssertEqual(driver.machine.dataSetupTimeouts, 1)
    }

    /// Seeded random scripts: every event kind, times moving forward, ticks among them.
    func testRandomScriptsMatchTheMachine() {
        for seed: UInt64 in [1, 2, 3, 4] {
            var random = SplitMix64(seed: seed)
            var time: TimeInterval = 0
            var counter: UInt64 = 0
            var steps: [(TimeInterval, GatewayEvent)] = []
            let kinds: [TransportKind] = [.bluetooth, .peerWiFi, .usb]
            let peers = [mac, otherMac, stranger]
            for _ in 0..<400 {
                time += random.unit() * 6
                let event: GatewayEvent
                switch random.below(19) {
                case 0: event = .userStart
                case 1: event = random.chance(30) ? .userStop : .tick
                case 2: event = .controlConnected
                case 3: event = .controlLost
                case 4: event = .clientAuthenticated(random.pick(peers))
                case 5: event = random.chance(30) ? .clientRevoked(random.pick(peers)) : .clientPaired(random.pick(peers))
                case 6: event = propose(UInt32(random.below(1_000)), random.pick(DataMode.allCases), random.pick(kinds))
                case 7:
                    let transports = Set(kinds.filter { _ in random.chance(70) })
                    event = .received(.capabilities(CapabilityAdvert(dataTransports: transports,
                                                                     features: random.chance(70) ? .supported : [])))
                case 8: event = .received(.ping(ControlPing(id: UInt32(random.below(100)))))
                case 9: event = .received(.settings(SessionSettings(mode: random.pick(DataMode.allCases))))
                case 10: event = random.chance(20) ? .received(.goodbye) : .tick
                case 11: event = .localTransportsChanged(Set(kinds.filter { _ in random.chance(70) }))
                case 12: event = .usbAttachment(random.chance(70))
                case 13: event = .cellularChanged(random.chance(70))
                case 14: event = .dataLinkBound(random.pick(kinds))
                case 15: event = .dataLinkClosed(random.pick(kinds))
                case 16:
                    counter += UInt64(random.below(3)) * 10_000
                    event = .demandSampled(GatewayDemandReading(time: time, bytesFromInternet: counter,
                                                                queuedBytes: random.below(3) * 1_000,
                                                                oldestQueuedAge: random.unit()))
                case 17: event = .pairingInProgress(random.chance(50))
                default: event = .tick
                }
                steps.append((time, event))
            }
            assertDriverMatchesMachine(steps)
        }
    }

    // MARK: Status

    func testStatusIsReportedOnlyWhenItChangesAndAfterItsPass() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, gatewayDriverServingSteps(at: 0))
        XCTAssertEqual(app.log.compactMap { entry -> GatewaySessionStatus? in
            if case .status(let status) = entry { return status }
            return nil
        }, [.waitingForClient, .authenticating, .clientConnected(mac), .serving(mac, .peerWiFi)])
        XCTAssertEqual(Array(app.log.suffix(2)), [.pass([]), .status(.serving(mac, .peerWiFi))])
    }

    // MARK: Wakes

    func testAWakeFiresATickAndTheTickIsTracedBeforeItsEffects() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, [(0, .userStart), (0, .controlConnected)])
        XCTAssertEqual(app.wakes, [10])
        let before = app.log.count
        now = 10
        app.fires.last?.fire()
        XCTAssertEqual(Array(app.log[before...]), [
            .trace(.controlTimeout(.authentication)), .pass([.disconnectControl]), .status(.waitingForClient),
        ])
    }

    /// A wake that fires from inside `schedule` is a queued tick: handled after its pass's `then`,
    /// not inside the pass.
    func testAWakeThatFiresWhileBusyIsHandledAfterThePass() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, gatewayDriverConnectSteps())
        app.fireAtOnce = true
        now = 1
        let before = app.log.count
        driver.post(propose(1, .auto, .peerWiFi)) { [unowned app] in app.log.append(.then("proposal")) }
        XCTAssertEqual(Array(app.log[before...]), [
            .pass([.armData(.peerWiFi), gatewayDriverAccepted(1)]), .wake(21), .then("proposal"), .pass([]),
        ])
        XCTAssertFalse(driver.isHandling)
        XCTAssertEqual(driver.machine.armed, .peerWiFi, "the early tick found nothing due")
    }

    /// R7's wake hazard on the iPhone: a control loss handed to the machine from inside an arm.
    /// Nested, the arm's setup wake (20) is requested after the loss's grace wake (35), so a timer
    /// that keeps only the latest request sleeps through the grace end. Run to completion, the
    /// grace wake comes last and ends the held session on time.
    func testALossPostedFromInsideAnArmKeepsTheGraceWakeLast() {
        let serving = gatewayDriverServingSteps(at: 1)
        var old = gatewayDriverReference(gatewayDriverMachine(), serving).machine
        let oldWakes = gatewayDriverOldNestedApply(&old, propose(2, .auto, .bluetooth), now: 5) { effect in
            effect == .armData(.bluetooth) ? .controlLost : nil
        }
        XCTAssertEqual(oldWakes, [35, 20], "nested: the stale setup wake is requested last")
        XCTAssertEqual(old.scheduledWake, 35)
        let staleTick = old.handle(.tick, now: 20)
        XCTAssertEqual(staleTick, [], "the tick at 20 asks for no wake, so 35 is never woken")

        let (app, driver) = makeGatewayDriver()
        runSteps(driver, serving)
        now = 5
        var controlUpAtDecision: Bool?
        app.onEffect = { [unowned driver] effect in
            switch effect {
            case .armData(.bluetooth): driver.post(.controlLost)  // as the app's endClientSession does
            case .send(.modeDecision): controlUpAtDecision = driver.machine.controlUp
            default: break
            }
        }
        let before = app.log.count
        driver.post(propose(2, .auto, .bluetooth))
        XCTAssertEqual(Array(app.log[before...]), [
            .pass([.armData(.bluetooth), gatewayDriverAccepted(2)]), .wake(20),
            .pass([.closeData(.bluetooth)]), .wake(35), .status(.controlRecovering(mac)),
        ])
        XCTAssertEqual(controlUpAtDecision, true, "the pass's last effect ran against the state it was computed for")
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake)

        // A timer that keeps only the latest request fires once, at the grace end.
        now = 35
        app.fires.last?.fire()
        XCTAssertEqual(app.log.last, .status(.waitingForClient))
        XCTAssertTrue(app.log.contains(.pass([.closeData(.peerWiFi)])), "the held data link closes")
        XCTAssertNil(driver.machine.client)
    }

    // MARK: Reentrant callbacks

    /// The app's arm that cannot start reports the path closed from inside `.armData`, with its
    /// trace. The decision still goes out in the same pass, then the trace and the close follow.
    func testAnArmFailurePostedFromInsideItsEffectRunsAfterThePassWithItsTrace() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, gatewayDriverConnectSteps())
        now = 1
        var armedAtDecision: TransportKind?
        app.onEffect = { [unowned driver] effect in
            switch effect {
            case .armData(let kind): driver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
            case .send(.modeDecision): armedAtDecision = driver.machine.armed
            default: break
            }
        }
        let before = app.log.count
        driver.post(propose(1, .auto, .peerWiFi))
        XCTAssertEqual(Array(app.log[before...]), [
            .pass([.armData(.peerWiFi), gatewayDriverAccepted(1)]), .wake(21),
            .trace(.dataLinkFailed(.peerWiFi)), .pass([]),
        ])
        XCTAssertEqual(armedAtDecision, .peerWiFi)
        XCTAssertNil(driver.machine.armed)
        XCTAssertNil(driver.machine.scheduledWake, "nothing is pending; the wake at 21 finds nothing to do")
        now = 21
        app.fires.last?.fire()
        XCTAssertEqual(app.log.last, .pass([]))
        XCTAssertEqual(driver.machine.dataSetupTimeouts, 0, "a released arm is not a missed deadline")
    }

    /// A trace callback that posts: the tick's effects run first, then the posted event.
    func testAnEventPostedFromATraceIsHandledAfterThatPass() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, gatewayDriverConnectSteps())
        now = 1
        driver.post(propose(1, .auto, .peerWiFi))
        app.onTraced = { [unowned driver] event in
            if event == .dataLinkFailed(.peerWiFi) { driver.post(propose(2, .auto, .bluetooth)) }
        }
        now = 21
        let before = app.log.count
        app.fires.last?.fire()
        XCTAssertEqual(Array(app.log[before...]), [
            .trace(.dataLinkFailed(.peerWiFi)), .pass([.closeData(.peerWiFi)]),
            .pass([.armData(.bluetooth), gatewayDriverAccepted(2)]), .wake(36),
        ])
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake)
    }

    /// Several events posted from one effect, one more from a `then`: all handled, first in
    /// first out, each `then` right after its own pass.
    func testEventsPostedWhileBusyAreHandledInOrderAndNothingIsLost() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, Array(gatewayDriverConnectSteps().prefix(4)))
        var posted = false
        var cellularInsidePass: Bool?
        app.onEffect = { [unowned app, unowned driver] effect in
            guard case .send(.capabilities) = effect, !posted else { return }
            posted = true
            driver.post(.cellularChanged(false)) { app.log.append(.then("cellular")) }
            driver.post(.received(.ping(ControlPing(id: 1)))) {
                app.log.append(.then("ping"))
                driver.post(.localTransportsChanged([.bluetooth])) { app.log.append(.then("transports")) }
            }
            driver.post(.received(.ping(ControlPing(id: 2)))) { app.log.append(.then("second ping")) }
            cellularInsidePass = driver.machine.cellularAvailable
        }
        let before = app.log.count
        driver.post(.clientAuthenticated(mac))
        XCTAssertEqual(Array(app.log[before...]), [
            .pass([.send(.capabilities(CapabilityAdvert(dataTransports: everything))),
                   .send(.gatewayStatus(GatewayStatus(cellularAvailable: true)))]),
            .status(.clientConnected(mac)),
            .pass([.send(.gatewayStatus(GatewayStatus(cellularAvailable: false)))]), .then("cellular"),
            .pass([.send(.pong(ControlPing(id: 1)))]), .then("ping"),
            .pass([]), .then("second ping"),
            .pass([.send(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth])))]), .then("transports"),
        ])
        XCTAssertEqual(cellularInsidePass, true, "nothing posted was handled inside the pass")
        XCTAssertFalse(driver.machine.cellularAvailable)
        XCTAssertEqual(driver.machine.localTransports, [.bluetooth])
        XCTAssertFalse(driver.isHandling)
    }

    /// The app's `linkReady` starts the mux only if the bound link became active. Posted from
    /// inside a pass, the event is not handled yet when `post` returns; `then` sees the state it
    /// left. Posted at top level, `then` runs before `post` returns.
    func testThenSeesTheStateItsEventLeft() {
        let (app, driver) = makeGatewayDriver()
        var ranAtTopLevel = false
        driver.post(.userStart) { ranAtTopLevel = true }
        XCTAssertTrue(ranAtTopLevel)
        runSteps(driver, Array(gatewayDriverConnectSteps().dropFirst()))
        now = 1
        var activeRightAfterPost: TransportKind?
        var activeInThen: TransportKind?
        app.onEffect = { [unowned driver] effect in
            guard effect == .armData(.peerWiFi) else { return }
            driver.post(.dataLinkBound(.peerWiFi), tracing: [.dataLinkReady(.peerWiFi)]) {
                activeInThen = driver.machine.active
            }
            activeRightAfterPost = driver.machine.active
        }
        let before = app.log.count
        driver.post(propose(1, .auto, .peerWiFi))
        XCTAssertNil(activeRightAfterPost)
        XCTAssertEqual(activeInThen, .peerWiFi)
        XCTAssertEqual(Array(app.log[before...]), [
            .pass([.armData(.peerWiFi), gatewayDriverAccepted(1)]), .wake(21),
            .trace(.dataLinkReady(.peerWiFi)), .pass([]), .status(.serving(mac, .peerWiFi)),
        ])
    }

    // MARK: Demand sampling

    func testDemandIsSampledOnlyWithAClientAndGivesTheMachinesReports() {
        let (app, driver) = makeGatewayDriver()
        var queueAsked = 0
        let bluetoothQueue = { () -> (bytes: Int, oldestAge: TimeInterval) in
            queueAsked += 1
            return (4_096, 0.25)
        }
        XCTAssertFalse(driver.sampleDemand(bytesFromInternet: 10, bluetoothQueue: bluetoothQueue), "stopped")
        driver.post(.userStart)
        let passes = app.log.count
        XCTAssertFalse(driver.sampleDemand(bytesFromInternet: 10, bluetoothQueue: bluetoothQueue), "no client")
        XCTAssertEqual(app.log.count, passes, "nothing posted")

        let connect = Array(gatewayDriverConnectSteps(features: [.gatewayDemand]).dropFirst())
        runSteps(driver, connect)
        var reference = gatewayDriverReference(gatewayDriverMachine(), [(TimeInterval(0), GatewayEvent.userStart)] + connect).machine
        now = 2
        XCTAssertTrue(driver.sampleDemand(bytesFromInternet: -5, bluetoothQueue: bluetoothQueue))
        XCTAssertEqual(queueAsked, 0, "the BLE queue is read only while BLE carries data")
        let baseline = reference.handle(.demandSampled(GatewayDemandReading(time: 2, bytesFromInternet: 0)), now: 2)
        XCTAssertEqual(baseline.count, 1)
        XCTAssertEqual(app.log.last, .pass(baseline), "the baseline report, a negative count read as 0")

        let bluetooth: [(TimeInterval, GatewayEvent)] = [(2, propose(1, .auto, .bluetooth)), (2, .dataLinkBound(.bluetooth))]
        runSteps(driver, bluetooth)
        for (time, event) in bluetooth { _ = reference.handle(event, now: time) }
        now = 3
        XCTAssertTrue(driver.sampleDemand(bytesFromInternet: 30_000, bluetoothQueue: bluetoothQueue))
        XCTAssertEqual(queueAsked, 1)
        let report = reference.handle(.demandSampled(GatewayDemandReading(time: 3, bytesFromInternet: 30_000,
                                                                         queuedBytes: 4_096, oldestQueuedAge: 0.25)), now: 3)
        XCTAssertEqual(app.log.last, .pass(report))
        guard case .send(.gatewayDemand(let sent))? = report.first else { return XCTFail("no report: \(report)") }
        XCTAssertEqual(sent.queuedBytes, 4_096)
        XCTAssertEqual(sent.oldestQueuedAgeMilliseconds, 250)
    }

    /// A reading taken from inside a pass is queued like an event and still sent.
    func testDemandSampledWhileBusyIsQueued() {
        let (app, driver) = makeGatewayDriver()
        runSteps(driver, gatewayDriverConnectSteps(features: [.gatewayDemand]))
        var inside: Bool?
        app.onEffect = { [unowned driver] effect in
            guard case .send(.gatewayStatus) = effect else { return }
            inside = driver.sampleDemand(bytesFromInternet: 1_000) { (bytes: 0, oldestAge: 0) }
        }
        now = 1
        let before = app.log.count
        driver.post(.cellularChanged(false))
        XCTAssertEqual(inside, true)
        XCTAssertEqual(app.log.count - before, 2, "the status pass, then the report's")
        guard case .pass(let effects) = app.log.last, case .send(.gatewayDemand)? = effects.first else {
            return XCTFail("no report: \(app.log.suffix(2))")
        }
    }

    func testSampleIntervalFollowsTheClient() {
        let (_, driver) = makeGatewayDriver()
        XCTAssertEqual(driver.sampleInterval(unattended: 30), 30, "no client")
        runSteps(driver, gatewayDriverConnectSteps())
        XCTAssertEqual(driver.sampleInterval(unattended: 30), driver.machine.recommendedSampleInterval)
        XCTAssertEqual(driver.sampleInterval(unattended: 30), 4, "no reports asked for: the idle interval")
        let (_, reporting) = makeGatewayDriver()
        runSteps(reporting, gatewayDriverConnectSteps(features: [.gatewayDemand]))
        XCTAssertEqual(reporting.sampleInterval(unattended: 30), 1)
    }

    // MARK: Trace status

    /// Drive the same machine-state-to-trace entry point the iPhone calls after each event.
    private func gatewayTrace(_ extra: [(TimeInterval, GatewayEvent)]) -> [TraceEntry] {
        let driver = GatewayDriver(machine: gatewayDriverMachine(), scheduler: GatewayDriverApp(), clock: { self.now })
        var trace = TraceRecorder(origin: 0)
        driver.onEffects = { [unowned driver] _ in
            trace.recordGatewayStatus(of: driver.machine, now: self.now)
        }
        runSteps(driver, gatewayDriverServingSteps(at: 1) + extra)
        // Exercise the JSON Lines that Diagnostics > Share diagnostics exports.
        let screened = TraceReport.screen(jsonLines: trace.exportJSONLines())
        XCTAssertEqual(screened.rejectedCount, 0)
        let parsed = TraceAnalysis.parse(jsonLines: screened.acceptedJSONLines)
        XCTAssertEqual(parsed.malformedLines, 0)
        return parsed.entries
    }

    func testExpiredGatewayGraceDoesNotTurnANewClientIntoARecovery() {
        let deadline = 2 + gatewayDriverMachine().controlLossGrace
        let entries = gatewayTrace([(2, .controlLost), (deadline, .tick),
                                    (deadline + 1, .controlConnected), (deadline + 2, .clientAuthenticated(otherMac))])
        XCTAssertTrue(entries.contains { $0.value.hasPrefix("controlRecovering(") })
        XCTAssertEqual(entries.last?.value, "controlConnected")
        XCTAssertFalse(entries.contains { $0.kind == "controlRecovered" })
    }

    func testRestoredGatewayControlIsRecordedOnceWithoutCellularInternet() {
        let entries = gatewayTrace([(2, .controlLost), (3, .cellularChanged(false)),
                                    (4, .controlConnected), (5, .clientAuthenticated(mac)),
                                    (6, .cellularChanged(true)), (7, .tick)])
        XCTAssertEqual(entries.filter { $0.kind == "controlRecovered" },
                       [TraceEntry(t: 5, kind: "controlRecovered", value: "3.0 s")])
        XCTAssertTrue(entries.contains { $0.t == 5 && $0.value == "offline(noCellular)" })
        XCTAssertEqual(entries.filter { $0.kind == "status" }.last?.t, 6, "unchanged status is not repeated")
    }

    func testTraceStatusSpeaksTheClientsVocabulary() {
        var machine = gatewayDriverMachine()
        func status(cellular: Bool = true) -> SessionStatus { GatewayDriver.traceStatus(of: machine, cellular: cellular) }
        XCTAssertEqual(status(), .stopped)
        _ = machine.handle(.userStart, now: 0)
        XCTAssertEqual(status(), .connectingControl)
        _ = machine.handle(.controlConnected, now: 0)
        XCTAssertEqual(status(), .authenticating)
        _ = machine.handle(.clientAuthenticated(mac), now: 0)
        XCTAssertEqual(status(), .controlConnected)
        _ = machine.handle(propose(1, .auto, .peerWiFi), now: 0)
        XCTAssertEqual(status(), .establishingData(.peerWiFi))
        _ = machine.handle(.dataLinkBound(.peerWiFi), now: 0)
        XCTAssertEqual(status(), .online(.peerWiFi))
        XCTAssertEqual(status(cellular: false), .offline(.noCellular))
        _ = machine.handle(.controlLost, now: 0)
        XCTAssertEqual(status(), .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 0))
    }
}
