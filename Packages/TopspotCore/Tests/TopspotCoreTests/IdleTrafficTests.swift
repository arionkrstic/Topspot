import Foundation
import XCTest
import TopspotCore

// MARK: - Idle traffic (P2, power)
//
// An authenticated, online session that carries no traffic for simulated hours, with both ends
// in one world: the Mac's `TransportCoordinator` (machine, policy, meter, probe) and the iPhone's
// `GatewayMachine` (with its `GatewayDemand`). Control messages cross at once, in order. Each end
// keeps one timer, as the apps' `WakeTimer` does: a wake request replaces the pending one. Each
// end's demand sampler reads at the interval its core recommends. Every count below is computed
// from the logic, not measured on a device. On an idle session BLE control is the radio that
// stays on, so each message counted here costs energy on both devices: a change that adds idle
// traffic must change these numbers on purpose (docs/EFFICIENCY.md, Wakeups).

/// What one end of the idle world did in one window.
private struct IdleCounts: Equatable {
    /// Control messages by kind, Mac to iPhone and iPhone to Mac.
    var macToPhone: [String: Int] = [:]
    var phoneToMac: [String: Int] = [:]
    /// Machine wakes that fired (one timer per end), stale ones included.
    var macWakes = 0
    var phoneWakes = 0
    /// Demand readings, that is sampler wakeups.
    var macReadings = 0
    var phoneReadings = 0
    /// Control link actions after setup: connect, authenticate or disconnect on the Mac,
    /// disconnect on the iPhone.
    var linkActions = 0

    var demandReports: Int { phoneToMac["gatewayDemand", default: 0] }
    var messages: Int { macToPhone.values.reduce(0, +) + phoneToMac.values.reduce(0, +) }
}

private func idleKind(_ message: ControlMessage) -> String {
    switch message {
    case .capabilities: return "capabilities"
    case .settings: return "settings"
    case .proposeMode: return "proposeMode"
    case .modeDecision: return "modeDecision"
    case .gatewayStatus: return "gatewayStatus"
    case .goodbye: return "goodbye"
    case .gatewayDemand: return "gatewayDemand"
    case .ping: return "ping"
    case .pong: return "pong"
    }
}

/// Both ends of one session with no application traffic.
private struct IdleWorld {
    private enum Delivery {
        case toPhone(ControlMessage), toMac(ControlMessage)
        /// The Mac opened a data path the iPhone armed: it binds there, then is ready here.
        case bind(TransportKind)
        /// The Mac closed a data path.
        case closed(TransportKind)
    }

    private(set) var client: TransportCoordinator<FixedRandom>
    private(set) var gateway: GatewayMachine
    private(set) var now: TimeInterval = 0
    private(set) var counts = IdleCounts()
    private var macTimer: TimeInterval?
    private var phoneTimer: TimeInterval?
    private var macReadingAt: TimeInterval = 1
    private var phoneReadingAt: TimeInterval = 1
    private var inFlight: [Delivery] = []
    private var settingUp = true

    init(mode: DataMode, recovery: RecoverySettings) {
        var configuration = SessionConfiguration()
        configuration.recovery = recovery
        client = TransportCoordinator(machine: makeMachine(mode: mode, local: allWireless, configuration: configuration),
                                      random: FixedRandom(value: 0.5))
        gateway = GatewayMachine(pairedClients: [mac], localTransports: allWireless)
    }

    /// Connects, authenticates both ends and brings the first data path up, all at t = 0.
    /// The samplers start with a baseline reading at t = 1.
    mutating func connect() {
        postPhone(.userStart)
        postPhone(.cellularChanged(true))
        postMac(.bluetoothChanged(.poweredOn))
        postMac(.userConnect(phone))
        postPhone(.controlConnected)
        postMac(.controlConnected(phone))
        // Both ends finish the Noise handshake before either reads the other's first messages.
        postMac(.peerAuthenticated(phone))
        postPhone(.clientAuthenticated(mac))
        flush()
        settingUp = false
    }

    /// Starts a new counting window; the session goes on unchanged.
    mutating func resetCounts() { counts = IdleCounts() }

    /// Runs every timer and reading due before `end`, earliest first; at equal times the Mac's
    /// timer, the iPhone's timer, the Mac's reading, then the iPhone's reading.
    mutating func run(until end: TimeInterval) {
        var steps = 0
        while true {
            steps += 1
            guard steps < 200_000 else { return XCTFail("the idle world did not settle by \(end)") }
            let next = [macTimer, phoneTimer, macReadingAt, phoneReadingAt].compactMap { $0 }.min() ?? end
            guard next < end else { return }
            now = next
            if macTimer == next {
                macTimer = nil
                counts.macWakes += 1
                postMac(.tick)
            } else if phoneTimer == next {
                phoneTimer = nil
                counts.phoneWakes += 1
                postPhone(.tick)
            } else if macReadingAt == next {
                counts.macReadings += 1
                let effects = client.record(DemandReading(time: now, bytesFromApps: 0, bytesForApps: 0)).effects
                takeMac(effects)
                flush()
                macReadingAt = now + client.recommendedSampleInterval(now: now)
                continue
            } else {
                counts.phoneReadings += 1
                postPhone(.demandSampled(GatewayDemandReading(time: now, bytesFromInternet: 0)))
                flush()
                phoneReadingAt = now + gateway.recommendedSampleInterval
                continue
            }
            flush()
        }
    }

    /// One event to each end at `now`, and its effects. (The machine's call and `take...` are
    /// separate statements, so no two accesses to this world overlap.)
    private mutating func postMac(_ event: SessionEvent) {
        let effects = client.handle(event, now: now)
        takeMac(effects)
    }

    private mutating func postPhone(_ event: GatewayEvent) {
        let effects = gateway.handle(event, now: now)
        takePhone(effects)
    }

    private mutating func takeMac(_ effects: [SessionEffect]) {
        for effect in effects {
            switch effect {
            case .wake(let at):
                macTimer = at
            case .send(let message):
                counts.macToPhone[idleKind(message), default: 0] += 1
                inFlight.append(.toPhone(message))
            case .openData(let kind):
                inFlight.append(.bind(kind))
            case .closeData(let kind):
                inFlight.append(.closed(kind))
            case .connectControl, .authenticate, .disconnectControl:
                if !settingUp { counts.linkActions += 1 }
            }
        }
    }

    private mutating func takePhone(_ effects: [GatewayEffect]) {
        for effect in effects {
            switch effect {
            case .wake(let at):
                phoneTimer = at
            case .send(let message):
                counts.phoneToMac[idleKind(message), default: 0] += 1
                inFlight.append(.toMac(message))
            case .disconnectControl:
                counts.linkActions += 1
            case .startAdvertising, .stopAdvertising, .armData, .closeData:
                // The iPhone's own close of a link it replaced reaches the Mac as nothing new:
                // the Mac closed or replaced that path itself.
                break
            }
        }
    }

    /// Delivers everything in flight, in order, at `now`.
    private mutating func flush() {
        var delivered = 0
        while !inFlight.isEmpty {
            delivered += 1
            guard delivered < 10_000 else { return XCTFail("control messages never settled at \(now)") }
            switch inFlight.removeFirst() {
            case .toPhone(let message):
                postPhone(.received(message))
            case .toMac(let message):
                postMac(.received(message))
            case .bind(let kind):
                postPhone(.dataLinkBound(kind))
                postMac(.dataReady(kind))
            case .closed(let kind):
                postPhone(.dataLinkClosed(kind))
            }
        }
    }
}

final class IdleTrafficTests: XCTestCase {
    private static let hour: TimeInterval = 3600

    /// Heartbeat pings in one idle hour, one way; the gateway answers each with one pong and the
    /// Mac wakes once for each. Before the idle pass the heartbeat pinged every interval (720,
    /// 240, 120 and 60 an hour); now a pong covers the interval after it, so it pings every
    /// other interval. The loss bound, `(3 + 1) x interval`, is unchanged.
    private static let heartbeatPingsPerHour: [RecoveryExperiment.Heartbeat: Int] =
        [.every5s: 360, .every15s: 120, .every30s: 60, .every60s: 30]

    private func idleWorld(_ mode: DataMode, _ recovery: RecoverySettings, expect transport: TransportKind,
                           file: StaticString = #filePath, line: UInt = #line) -> IdleWorld {
        var world = IdleWorld(mode: mode, recovery: recovery)
        world.connect()
        XCTAssertEqual(world.client.status, .online(transport), "\(mode) \(recovery.label)", file: file, line: line)
        XCTAssertEqual(world.gateway.status, .serving(mac, transport), "\(mode) \(recovery.label)", file: file, line: line)
        return world
    }

    /// The default configuration in Auto: the first hour is the session's start (setup at 0, the
    /// demand-based demotion to BLE at 62 s after 60 s of low demand), the second hour is idle.
    func testTheDefaultSessionSendsNothingOverControlWhileIdle() {
        var world = idleWorld(.auto, .control, expect: .peerWiFi)
        world.run(until: Self.hour)
        let first = world.counts
        XCTAssertEqual(world.client.status, .online(.bluetooth), "idle Auto demoted to BLE")
        // Setup: both adverts, the Mac's settings, the gateway's status, the peer Wi-Fi proposal
        // and its decision, the gateway's baseline demand report at 1 s, then the demotion's
        // proposal and decision at 62 s. Nothing after that.
        XCTAssertEqual(first.macToPhone, ["capabilities": 1, "settings": 1, "proposeMode": 2])
        XCTAssertEqual(first.phoneToMac, ["capabilities": 1, "gatewayStatus": 1, "modeDecision": 2, "gatewayDemand": 1])
        // One stale wake each for the setup deadlines met at 0 (fires at 20) and at 62 (fires
        // at 77): nothing can withdraw a timer once a deadline is met.
        XCTAssertEqual(first.macWakes, 2)
        XCTAssertEqual(first.phoneWakes, 2)
        // 1, 2, 3 and 4 s, then every 4 s; the Mac reads once at 62 for the demotion it timed.
        XCTAssertEqual(first.macReadings, 903)
        XCTAssertEqual(first.phoneReadings, 902)
        XCTAssertEqual(first.linkActions, 0)

        world.resetCounts()
        world.run(until: 2 * Self.hour)
        let idle = world.counts
        XCTAssertEqual(idle.messages, 0, "no control message in an idle hour: \(idle.macToPhone) \(idle.phoneToMac)")
        XCTAssertEqual(idle.demandReports, 0, "an idle gateway reports nothing")
        XCTAssertEqual(idle.macWakes, 0, "no machine deadline while idle")
        XCTAssertEqual(idle.phoneWakes, 0)
        XCTAssertEqual(idle.macReadings, 900, "one reading every 4 s")
        XCTAssertEqual(idle.phoneReadings, 900)
        XCTAssertEqual(idle.linkActions, 0)
        XCTAssertEqual(world.client.status, .online(.bluetooth))
    }

    /// Manual modes never move data on demand: an idle hour is silent on control as in Auto.
    func testManualModesAreSilentOnControlWhileIdle() {
        for (mode, transport) in [(DataMode.bluetoothOnly, TransportKind.bluetooth), (.peerWiFiOnly, .peerWiFi)] {
            var world = idleWorld(mode, .control, expect: transport)
            world.run(until: Self.hour)
            XCTAssertEqual(world.counts.macToPhone, ["capabilities": 1, "settings": 1, "proposeMode": 1], "\(mode)")
            XCTAssertEqual(world.counts.phoneToMac, ["capabilities": 1, "gatewayStatus": 1, "modeDecision": 1,
                                                     "gatewayDemand": 1], "\(mode)")
            world.resetCounts()
            world.run(until: 2 * Self.hour)
            let idle = world.counts
            XCTAssertEqual(idle.messages, 0, "\(mode)")
            XCTAssertEqual(idle.macWakes + idle.phoneWakes, 0, "\(mode)")
            XCTAssertEqual(idle.macReadings, 900, "\(mode)")
            XCTAssertEqual(idle.phoneReadings, 900, "\(mode)")
            XCTAssertEqual(world.client.status, .online(transport), "\(mode)")
        }
    }

    /// The W2.3 heartbeat variants: the only idle control traffic is the heartbeat's ping and the
    /// gateway's pong, one pair every other interval, and the Mac wakes once per ping.
    func testHeartbeatVariantsPingEveryOtherIntervalWhileIdle() {
        for heartbeat in [RecoveryExperiment.Heartbeat.every5s, .every15s, .every30s, .every60s] {
            let label = "hb\(Int(heartbeat.seconds))"
            guard let pings = Self.heartbeatPingsPerHour[heartbeat] else { return XCTFail(label) }
            var world = idleWorld(.auto, RecoverySettings(heartbeat: heartbeat), expect: .peerWiFi)
            world.run(until: Self.hour)
            let first = world.counts
            XCTAssertEqual(first.macToPhone, ["capabilities": 1, "settings": 1, "proposeMode": 2, "ping": pings], label)
            XCTAssertEqual(first.phoneToMac, ["capabilities": 1, "gatewayStatus": 1, "modeDecision": 2,
                                              "gatewayDemand": 1, "pong": pings], label)
            // The heartbeat is always the Mac's earliest deadline when a setup deadline is met,
            // so no Mac wake is stale; the iPhone's two stale setup wakes are as in the control.
            XCTAssertEqual(first.macWakes, pings, label)
            XCTAssertEqual(first.phoneWakes, 2, label)
            XCTAssertEqual(first.macReadings, 903, label)
            XCTAssertEqual(first.phoneReadings, 902, label)

            world.resetCounts()
            world.run(until: 2 * Self.hour)
            let idle = world.counts
            XCTAssertEqual(idle.macToPhone, ["ping": pings], label)
            XCTAssertEqual(idle.phoneToMac, ["pong": pings], label)
            XCTAssertEqual(idle.macWakes, pings, "\(label): one Mac wake per ping")
            XCTAssertEqual(idle.phoneWakes, 0, label)
            XCTAssertEqual(idle.macReadings, 900, label)
            XCTAssertEqual(idle.phoneReadings, 900, label)
            XCTAssertEqual(idle.linkActions, 0, label)
            XCTAssertEqual(world.client.machine.heartbeatLosses, 0, label)
            XCTAssertEqual(world.client.status, .online(.bluetooth), label)
        }
    }

    /// BLE credit on an idle link: each end grants its receive window once, sealed in the control
    /// session after the adverts, and nothing more while no data is read, however often the
    /// adapter offers the link a fragment (here every 4 s, the idle sampling interval).
    func testAnIdleSealedBLELinkGrantsOnlyItsInitialCredit() throws {
        var macEnd = BLEFlowEndpoint(maximumWriteLength: 185)
        var phoneEnd = BLEFlowEndpoint(maximumWriteLength: 185)
        XCTAssertNil(macEnd.sealedGrantDue(), "no credit before authentication")
        try macEnd.negotiateCredit(sealed: true)
        try phoneEnd.negotiateCredit(sealed: true)
        var grants = try Self.offer(&macEnd, to: &phoneEnd, now: 0) + Self.offer(&phoneEnd, to: &macEnd, now: 0)
        XCTAssertEqual(grants, 2, "one initial grant each way")
        var time: TimeInterval = 0
        while time < 2 * Self.hour {
            time += 4
            grants += try Self.offer(&macEnd, to: &phoneEnd, now: time) + Self.offer(&phoneEnd, to: &macEnd, now: time)
        }
        XCTAssertEqual(grants, 2, "no grant while idle")
        XCTAssertEqual(macEnd.metrics(now: time).grantsSent, 1)
        XCTAssertEqual(phoneEnd.metrics(now: time).grantsSent, 1)
        XCTAssertEqual(macEnd.metrics(now: time).availableCredit, UInt64(BLEFlowConfiguration().receiveWindow))
    }

    /// One offer of the link: a sealed grant if one is owed (sealed here as its own bytes, as the
    /// control session would after opening), then every fragment to the peer. Returns the grants
    /// the peer took in.
    private static func offer(_ from: inout BLEFlowEndpoint, to: inout BLEFlowEndpoint, now: TimeInterval) throws -> Int {
        if let grant = from.sealedGrantDue() { try from.queueSealedGrant(grant, sealed: grant.encoded()) }
        var grants = 0
        for result in try drain(&from, into: &to, now: now) {
            if case .control(let plaintext) = result, BLECreditGrant.isGrant(plaintext) {
                _ = try to.receiveSealedGrant(plaintext)
                grants += 1
            }
        }
        return grants
    }
}

// MARK: - The heartbeat's skipped wake keeps every bound

final class IdleHeartbeatTests: XCTestCase {
    func testAnAnsweredIntervalSkipsOneWakeAndOnePing() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        XCTAssertEqual(beat.poll(now: 5, mayPing: true), .send(ControlPing(id: 0x8000_0000), wakeAt: 10))
        XCTAssertEqual(beat.nextDue, 10)
        beat.notePong(now: 5.2)
        XCTAssertEqual(beat.nextDue, 15, "the due time at 10 could only count a miss")
        XCTAssertEqual(beat.poll(now: 10, mayPing: true), .none, "a tick for another deadline does nothing here")
        XCTAssertEqual(beat.poll(now: 15, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 20))
        XCTAssertEqual(beat.misses, 2, "the misses at 10 and 15 both counted")
        XCTAssertEqual(beat.pingsSent, 2)
    }

    func testAPongAfterTheSkippedDueTimeCoversTheNextInterval() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        _ = beat.poll(now: 5, mayPing: true)
        beat.notePong(now: 6)
        beat.notePong(now: 12)  // a latency probe answered after the skipped due time at 10
        XCTAssertEqual(beat.nextDue, 15)
        XCTAssertEqual(beat.poll(now: 15, mayPing: true), .wait(wakeAt: 20), "answered at 12: no ping at 15")
        XCTAssertEqual(beat.misses, 1)
        XCTAssertEqual(beat.nextDue, 20)
        XCTAssertEqual(beat.poll(now: 20, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 25))
    }

    func testAMessageAfterTheSkippedDueTimeResetsItsMiss() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        _ = beat.poll(now: 5, mayPing: true)
        beat.notePong(now: 6)
        beat.noteInbound(now: 11)  // a demand report: resets the misses, does not replace a ping
        XCTAssertEqual(beat.poll(now: 15, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 20))
        XCTAssertEqual(beat.misses, 1, "the miss at 10 was reset at 11")
    }

    /// Silence right after an answer: lost no later than `lossBound` after the answer, exactly
    /// when a wake at every interval would have declared it.
    func testSilenceAfterAnAnswerIsLostWithinTheSameBound() {
        for missBudget in 1...4 {
            var beat = ControlHeartbeat(interval: 5, missBudget: missBudget)
            _ = beat.start(now: 0)
            _ = beat.poll(now: 5, mayPing: true)
            beat.notePong(now: 5)
            var lostAt: TimeInterval?
            var wakes = 0
            while lostAt == nil, let due = beat.nextDue, wakes < 20 {
                wakes += 1
                if beat.poll(now: due, mayPing: true) == .controlLost { lostAt = due }
            }
            // Due times at 10, 15, ...: misses 1 at 10 (skipped), lost at 10 + budget x 5.
            XCTAssertEqual(lostAt, 10 + Double(missBudget) * 5, "budget \(missBudget)")
            XCTAssertLessThanOrEqual(lostAt.map { $0 - 5 } ?? .infinity, beat.lossBound, "budget \(missBudget)")
            XCTAssertEqual(wakes, missBudget, "budget \(missBudget): the due time at 10 is not woken for")
        }
    }

    func testALateWakeAfterAnAnswerStillSendsOnePing() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        _ = beat.poll(now: 5, mayPing: true)
        beat.notePong(now: 5.5)
        // Suspended for a minute: the skipped due time at 10 and this one count, one ping goes.
        XCTAssertEqual(beat.poll(now: 60, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 65))
        XCTAssertEqual(beat.misses, 2)
        XCTAssertEqual(beat.poll(now: 60, mayPing: true), .none)
    }

    /// Random scripts: a peer that answers every ping within one interval and sometimes sends
    /// other messages, and that may go silent for good. Polls happen at `nextDue` (the machine's
    /// wake) and at random other times (ticks for other deadlines). A live peer is never declared
    /// lost; a silent one is declared lost no later than `lossBound` after its last message; an
    /// idle live peer gets at most one ping every other interval.
    func testRandomScriptsKeepTheLossBoundAndNeverDropALivePeer() {
        var rng = SplitMix64(seed: 0x1D1E_7A11)
        for script in 0..<300 {
            let interval = [5.0, 15, 30, 60][rng.below(4)]
            let silentAt: TimeInterval = rng.chance(50) ? Double(rng.below(40)) * interval + rng.unit() * interval : .infinity
            let roundTrip = 0.01 + rng.unit() * interval * 0.9
            let chatty = rng.chance(30)
            let horizon = silentAt.isFinite ? silentAt + 10 * interval : 200 * interval
            var beat = ControlHeartbeat(interval: interval)
            _ = beat.start(now: 0)
            var answers: [TimeInterval] = []
            var nextOther: TimeInterval = chatty ? 0.01 + rng.unit() * 3 * interval : .infinity
            var nextStray: TimeInterval = 0.01 + rng.unit() * 2 * interval
            var lastHeard: TimeInterval = 0
            var lostAt: TimeInterval?
            var steps = 0
            while lostAt == nil, steps < 20_000 {
                steps += 1
                guard let due = beat.nextDue else { XCTFail("script \(script): stopped without a loss"); break }
                let answer = answers.min() ?? .infinity
                let now = min(due, answer, nextOther, nextStray)
                guard now <= horizon else { break }
                if now == answer {
                    answers.removeAll { $0 == answer }
                    if now < silentAt { beat.notePong(now: now); lastHeard = now }
                } else if now == nextOther {
                    if now < silentAt { beat.noteInbound(now: now); lastHeard = now }
                    nextOther = now < silentAt ? now + 0.01 + rng.unit() * 3 * interval : .infinity
                } else if now == nextStray {
                    // A tick for another deadline: it may act only when the heartbeat is due.
                    let decision = beat.poll(now: now, mayPing: true)
                    if now < due { XCTAssertEqual(decision, .none, "script \(script) at \(now)") }
                    if case .send = decision { answers.append(now + roundTrip) }
                    if decision == .controlLost { lostAt = now }
                    nextStray = now + 0.01 + rng.unit() * 2 * interval
                } else {
                    switch beat.poll(now: now, mayPing: true) {
                    case .send: answers.append(now + roundTrip)
                    case .controlLost: lostAt = now
                    case .wait: break
                    case .none: XCTFail("script \(script): a wake at nextDue \(now) did nothing")
                    }
                }
            }
            if silentAt.isFinite {
                guard let lost = lostAt else {
                    XCTFail("script \(script): a silent peer was never declared lost")
                    continue
                }
                XCTAssertGreaterThanOrEqual(lost, silentAt, "script \(script): declared lost while the peer was live")
                XCTAssertLessThanOrEqual(lost - lastHeard, beat.lossBound + 1e-9, "script \(script)")
            } else {
                XCTAssertNil(lostAt, "script \(script): a live peer answering within one interval was declared lost")
                if !chatty {
                    XCTAssertLessThanOrEqual(beat.pingsSent, Int(horizon / (2 * interval)) + 1,
                                             "script \(script): more than one ping every other interval")
                }
            }
        }
    }
}
