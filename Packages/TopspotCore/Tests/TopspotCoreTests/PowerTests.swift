import Foundation
import XCTest
import TopspotCore

// MARK: - Fewer wakeups (P2.2)
//
// Logic only: counts of wakes and samples here are computed by the machines, not measured on
// devices. docs/POWER.md derives the per-minute figures from the same rules.

/// A scheduler that keeps one timer, as docs/POWER.md recommends for the apps: each wake
/// request replaces the pending one. It fires the pending wake whenever the clock passes it and
/// logs every other effect with its time.
private struct OneTimer<Effect: Equatable> {
    let wakeTime: (Effect) -> TimeInterval?
    var pending: TimeInterval?
    /// Wake requests, as an app scheduling one timer per request would create timers.
    var requests = 0
    /// Times the timer fired, that is wakeups.
    var fired: [TimeInterval] = []
    var log: [(time: TimeInterval, effect: Effect)] = []

    mutating func take(_ effects: [Effect], at time: TimeInterval) {
        XCTAssertLessThanOrEqual(effects.compactMap(wakeTime).count, 1, "at most one wake per event (t=\(time))")
        for effect in effects {
            if let at = wakeTime(effect) {
                pending = at
                requests += 1
            } else {
                log.append((time: time, effect: effect))
            }
        }
    }

    /// Fires the pending wake while it is due by `time`; `tick` handles one tick.
    mutating func advance(to time: TimeInterval, _ tick: (TimeInterval) -> [Effect]) {
        while let at = pending, at <= time {
            pending = nil
            fired.append(at)
            take(tick(at), at: at)
        }
    }

    func times(of effect: Effect) -> [TimeInterval] {
        log.filter { $0.effect == effect }.map { $0.time }
    }
}

final class WakeCoalescingTests: XCTestCase {
    /// RecoverySwitchMachineTests' Auto script under a one-timer scheduler. Before P2.2 the
    /// machine asked for six wakes here (10, 10, 21, 40, 11, 21) and the Mac's scheduler, one
    /// timer per request, woke six times; five of those found nothing to do. Now it asks for seven
    /// (30, 10, 10, 21, 11, 40, 21: the first is the D1.6 connection deadline, replaced before it
    /// fires) and, because each request replaces the last, wakes twice: the recovery at 11, and
    /// once more at 21 for the authentication deadline that was met at 12 (nothing can withdraw a
    /// timer).
    func testTheAutoScriptWakesTwiceInsteadOfSixTimes() {
        var machine = makeMachine()
        var timer = OneTimer<SessionEffect>(wakeTime: sessionWake)
        func post(_ event: SessionEvent, at time: TimeInterval) {
            timer.advance(to: time) { machine.handle(.tick, now: $0) }
            timer.take(machine.handle(event, now: time), at: time)
            XCTAssertEqual(machine.scheduledWake, machine.nextDeadline, "\(event)")
        }
        let advert = CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi])
        post(.bluetoothChanged(.poweredOn), at: 0)
        post(.userConnect(phone), at: 0)
        post(.controlConnected(phone), at: 0)
        post(.peerAuthenticated(phone), at: 0)
        post(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), at: 0)
        post(.received(.capabilities(advert)), at: 0)
        post(.received(.modeDecision(ModeDecision(proposalID: 1, accepted: true))), at: 1)
        post(.dataReady(.peerWiFi), at: 2)
        post(.controlLost, at: 10)
        post(.controlConnected(phone), at: 11)
        post(.peerAuthenticated(phone), at: 12)
        post(.received(.capabilities(advert)), at: 12)
        timer.advance(to: 60) { machine.handle(.tick, now: $0) }

        XCTAssertEqual(timer.times(of: .connectControl(phone)), [0, 11], "recovery at 11, from the one wake")
        XCTAssertEqual(timer.requests, 7, "six, plus the connection deadline of the first attempt (D1.6)")
        XCTAssertEqual(timer.fired, [11, 21])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        XCTAssertNil(machine.nextDeadline, "online and idle: no wake at all")
    }

    /// Every deadline fires on time when only the latest wake is kept: three authentication
    /// timeouts, the grace window from the first loss, and the recovery attempts between them.
    /// Before P2.2 the same sequence asked for ten wakes, three of them for the grace window at
    /// 40, and a scheduler that kept only the latest would have lost the grace wake. Now each of
    /// the eight wakeups does work. The eleventh request is the connection deadline (D1.6) of the
    /// attempt started at 51.5, after this test's window.
    func testEveryDeadlineFiresOnTimeWithOneTimer() {
        var machine = onlineMachine()
        var timer = OneTimer<SessionEffect>(wakeTime: sessionWake)
        func post(_ event: SessionEvent, at time: TimeInterval) {
            timer.advance(to: time) { machine.handle(.tick, now: $0) }
            timer.take(machine.handle(event, now: time), at: time)
            XCTAssertEqual(machine.scheduledWake, machine.nextDeadline, "\(event)")
        }
        post(.controlLost, at: 10)
        post(.controlConnected(phone), at: 11)        // never authenticates
        post(.controlConnected(phone), at: 22.5)
        post(.controlConnected(phone), at: 35.5)
        timer.advance(to: 60) { machine.handle(.tick, now: $0) }

        XCTAssertEqual(timer.times(of: .disconnectControl), [21, 32.5, 45.5], "each authentication deadline on time")
        XCTAssertEqual(timer.times(of: .closeData(.peerWiFi)), [40], "grace from the first loss, on time")
        XCTAssertEqual(timer.times(of: .connectControl(phone)), [11, 22.5, 35.5, 51.5])
        XCTAssertEqual(timer.fired, [11, 21, 22.5, 32.5, 35.5, 40, 45.5, 51.5])
        XCTAssertEqual(timer.requests, 11)
        XCTAssertEqual(machine.authenticationTimeouts, 3)
    }

    /// The gateway's setup, authentication and grace deadlines under a one-timer scheduler.
    /// Before P2.2 this asked for seven wakes, each a wakeup; now three, each doing work.
    func testGatewayDeadlinesFireOnTimeWithOneTimer() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything)
        var timer = OneTimer<GatewayEffect>(wakeTime: gatewayWake)
        func post(_ event: GatewayEvent, at time: TimeInterval) {
            timer.advance(to: time) { gateway.handle(.tick, now: $0) }
            timer.take(gateway.handle(event, now: time), at: time)
            XCTAssertEqual(gateway.scheduledWake, gateway.nextDeadline, "\(event)")
        }
        post(.userStart, at: 0)
        post(.controlConnected, at: 0)
        post(.clientAuthenticated(mac), at: 0)
        post(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), at: 1)
        post(.dataLinkBound(.peerWiFi), at: 1)
        post(.controlLost, at: 5)
        post(.controlConnected, at: 6)    // never authenticates
        post(.controlConnected, at: 20)   // nor does this one
        timer.advance(to: 60) { gateway.handle(.tick, now: $0) }

        XCTAssertEqual(timer.times(of: .disconnectControl), [16, 30])
        XCTAssertEqual(timer.times(of: .closeData(.peerWiFi)), [35], "grace from the first loss at 5")
        XCTAssertEqual(timer.fired, [16, 30, 35])
        XCTAssertNil(gateway.active)
    }

    /// A tick with nothing due changes nothing and asks for nothing, however often it comes.
    func testTickIsIdempotentWhenNothingIsDue() {
        var machine = onlineMachine()
        _ = machine.handle(.controlLost, now: 10)
        XCTAssertEqual(machine.handle(.tick, now: 11), [.connectControl(phone), .wake(at: 40)])
        XCTAssertEqual(machine.handle(.tick, now: 11), [])
        XCTAssertEqual(machine.handle(.tick, now: 39), [])
        XCTAssertEqual(machine.scheduledWake, 40)

        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything)
        _ = gateway.handle(.userStart, now: 0)
        XCTAssertEqual(gateway.handle(.controlConnected, now: 0), [.wake(at: 10)])
        XCTAssertEqual(gateway.handle(.tick, now: 5), [])
        XCTAssertEqual(gateway.handle(.tick, now: 10), [.disconnectControl])
        XCTAssertEqual(gateway.handle(.tick, now: 10), [])
        XCTAssertNil(gateway.scheduledWake)
    }

    /// A deadline a tick cannot act on yet never causes a wake: while a connection is being
    /// attempted, a pending recovery time is not a deadline, so no wake repeats without progress.
    /// The attempt's own connection deadline (D1.6) is the only wake.
    func testNoWakeForADeadlineATickCannotActOn() {
        var machine = makeMachine()
        machine.establishControl()
        XCTAssertEqual(machine.handle(.bluetoothChanged(.poweredOff), now: 5), [.wake(at: 6)], "recovery at 6")
        XCTAssertEqual(machine.handle(.bluetoothChanged(.poweredOn), now: 5.5), [.connectControl(phone), .wake(at: 35.5)])
        XCTAssertEqual(machine.nextDeadline, 35.5, "connecting, with no live data: only the connection deadline")
        XCTAssertEqual(machine.handle(.tick, now: 6), [])

        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything)
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        XCTAssertEqual(gateway.handle(.pairingInProgress(true), now: 1), [])
        XCTAssertNil(gateway.nextDeadline, "pairing holds the authentication deadline")
    }
}

// MARK: - Idle sampling (P2.2)

final class IdleSamplingTests: XCTestCase {
    private func reading(_ time: TimeInterval, _ bytes: UInt64, queued: Int = 0) -> DemandReading {
        DemandReading(time: time, bytesFromApps: bytes, bytesForApps: 0, queuedBytes: queued,
                      oldestQueuedAge: queued > 0 ? 0.2 : 0)
    }

    func testTheMeterSlowsAfterThreeQuietSamplesAndSpeedsUpOnDemand() throws {
        var meter = DemandMeter()
        XCTAssertEqual(meter.recommendedInterval, 1, "no baseline yet")
        XCTAssertNil(meter.record(reading(0, 0)))
        for second in 1...3 {
            XCTAssertEqual(meter.recommendedInterval, 1)
            XCTAssertNotNil(meter.record(reading(TimeInterval(second), UInt64(second) * 500)), "background chatter is quiet")
        }
        XCTAssertEqual(meter.quietSamples, 3)
        XCTAssertEqual(meter.recommendedInterval, 4)

        // A reading on the slower timer is a sample over its real window, not a gap.
        let burst = try XCTUnwrap(meter.record(reading(7, 1_500 + 200_000)))
        XCTAssertEqual(burst.window, 4)
        XCTAssertEqual(burst.sample.offeredBytesPerSecond, 50_000)
        XCTAssertEqual(meter.gaps, 0)
        XCTAssertEqual(meter.recommendedInterval, 1, "demand: back to 1 s at once")

        // A queue is never quiet, whatever the rate.
        var queued = DemandMeter()
        _ = queued.record(reading(0, 0))
        for second in 1...5 { _ = queued.record(reading(TimeInterval(second), 0, queued: 10)) }
        XCTAssertEqual(queued.recommendedInterval, 1)
    }

    func testTheIdleIntervalStaysInsideTheGapLimit() {
        XCTAssertEqual(DemandMeter(configuration: DemandMeterConfiguration(idleInterval: 60)).configuration.idleInterval, 4,
                       "at most maximumGap - interval, so a slow reading is never a gap")
        XCTAssertEqual(DemandMeter(configuration: DemandMeterConfiguration(idleInterval: .nan)).configuration.idleInterval, 1)
        XCTAssertEqual(DemandMeter(configuration: DemandMeterConfiguration(idleInterval: 0.2)).configuration.idleInterval, 1)
        XCTAssertEqual(DemandMeter(configuration: DemandMeterConfiguration(quietSamplesBeforeIdle: 0)).configuration
                        .quietSamplesBeforeIdle, 1)
        XCTAssertEqual(GatewayDemand(configuration: GatewayDemandConfiguration(idleInterval: .infinity)).configuration
                        .idleInterval, 4)
        XCTAssertEqual(GatewayDemand(configuration: GatewayDemandConfiguration(maximumGap: 3, idleInterval: 10)).configuration
                        .idleInterval, 2)
    }

    /// D03 asks for a promotion after 3 s above 30 KB/s. A burst that starts just after an idle
    /// reading is seen at the next one, at most the idle interval (4 s) later, and readings are
    /// 1 s apart from then on: the promotion comes within 3 s + 4 s of the burst's start.
    func testABurstAfterIdlePromotesWithinTheD03WindowPlusTheIdleInterval() throws {
        let rig = CoordinatorRig.onBluetoothInAuto()
        let idleInterval = rig.coordinator.meter.configuration.idleInterval
        var time: TimeInterval = 2
        var interval: TimeInterval = 1
        while time < 20 || interval < idleInterval {
            guard time < 100 else { return XCTFail("the sampler never slowed down") }
            rig.record(reading(time, 0))
            interval = rig.coordinator.recommendedSampleInterval(now: time)
            time += interval
        }
        XCTAssertEqual(interval, idleInterval)
        let burst = time - interval + 0.01  // just after the last idle reading
        var promotedAt: TimeInterval?
        while promotedAt == nil && time < burst + 30 {
            rig.record(reading(time, UInt64(60_000 * (time - burst))))
            if !rig.proposalLog(after: burst).isEmpty { promotedAt = time }
            time += rig.coordinator.recommendedSampleInterval(now: time)
        }
        let promoted = try XCTUnwrap(promotedAt)
        XCTAssertEqual(rig.proposalLog(after: burst).map(\.transport), [.peerWiFi])
        XCTAssertLessThanOrEqual(promoted - burst, PolicyConfiguration().promoteSustain + idleInterval)
        XCTAssertGreaterThan(promoted - burst, PolicyConfiguration().promoteSustain)
    }

    /// A backlog promotes at the first reading after it builds up: at most the idle interval.
    func testABacklogAfterIdlePromotesAtTheNextReading() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        var time: TimeInterval = 2
        for _ in 0..<10 {
            rig.record(reading(time, 0))
            time += rig.coordinator.recommendedSampleInterval(now: time)
        }
        XCTAssertEqual(rig.coordinator.recommendedSampleInterval(now: time), 4)
        rig.record(reading(time, 0, queued: 70_000))
        XCTAssertEqual(rig.proposalLog(after: 1).map(\.transport), [.peerWiFi])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.queueBacklog))
    }

    /// Idle on peer Wi-Fi, the sampler slows down but still samples when the D03 demotion falls
    /// due: 60 s after the first low sample at 2, at 62, with 19 readings instead of 62.
    func testAnIdlePeerWiFiLinkStillDemotesOnTime() {
        let rig = CoordinatorRig()
        rig.start()
        var time: TimeInterval = 1
        var readings = 0
        while rig.proposalLog(after: 0).isEmpty && time <= 70 {
            rig.record(reading(time, 0))
            readings += 1
            time += rig.coordinator.recommendedSampleInterval(now: time)
        }
        XCTAssertEqual(rig.proposalLog(after: 0), [RigProposal(time: 62, transport: .bluetooth)])
        XCTAssertEqual(readings, 19)
    }

    func testNoIdleIntervalWhileAPathIsBeingNegotiated() {
        let rig = CoordinatorRig.onBluetoothInAuto(linkSetup: 5)
        var time: TimeInterval = 6
        for _ in 0..<6 {
            rig.record(reading(time, 0))
            time += rig.coordinator.recommendedSampleInterval(now: time)
        }
        XCTAssertEqual(rig.coordinator.recommendedSampleInterval(now: time), 4)
        rig.record(reading(time, 0, queued: 70_000))  // promotes; peer Wi-Fi is ready 5 s later
        XCTAssertEqual(rig.coordinator.machine.candidate, .peerWiFi)
        // Quiet again while peer Wi-Fi comes up (the first quiet window still holds the probe's
        // round trip, so it takes four readings to count three quiet samples).
        for offset in 1...4 { rig.record(reading(time + TimeInterval(offset), 0)) }
        XCTAssertEqual(rig.coordinator.meter.recommendedInterval, 4)
        XCTAssertEqual(rig.coordinator.machine.candidate, .peerWiFi)
        XCTAssertEqual(rig.coordinator.recommendedSampleInterval(now: time + 4), 1, "a candidate is coming up")
    }

    func testTheGatewaySlowsWhileQuietAndReportsTheSpanAfterIdle() throws {
        var demand = GatewayDemand()
        XCTAssertEqual(demand.recommendedInterval, 1)
        XCTAssertNotNil(demand.next(GatewayDemandReading(time: 0, bytesFromInternet: 100)), "baseline")
        for second in 1...3 { XCTAssertNil(demand.next(GatewayDemandReading(time: TimeInterval(second), bytesFromInternet: 100))) }
        XCTAssertEqual(demand.recommendedInterval, 4)
        XCTAssertNil(demand.next(GatewayDemandReading(time: 7, bytesFromInternet: 100)))
        let report = try XCTUnwrap(demand.next(GatewayDemandReading(time: 11, bytesFromInternet: 40_100)))
        XCTAssertEqual(report.spanMilliseconds, 4_000, "the slower reading keeps the span, so the Mac gets a rate")
        XCTAssertEqual(demand.recommendedInterval, 1)
        _ = demand.next(GatewayDemandReading(time: 12, bytesFromInternet: 40_100, queuedBytes: 5, oldestQueuedAge: 0.1))
        XCTAssertEqual(demand.recommendedInterval, 1, "a queue is never quiet")
    }

    func testTheGatewayMachineRecommendsTheIdleIntervalWhenNoReportCanGo() {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything)
        XCTAssertEqual(gateway.recommendedSampleInterval, 4, "stopped")
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        XCTAssertEqual(gateway.recommendedSampleInterval, 4, "the client has not asked for reports")
        _ = gateway.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 0)
        XCTAssertEqual(gateway.recommendedSampleInterval, 1)
        for second in 1...4 {
            _ = gateway.handle(.demandSampled(GatewayDemandReading(time: TimeInterval(second), bytesFromInternet: 0)),
                               now: TimeInterval(second))
        }
        XCTAssertEqual(gateway.recommendedSampleInterval, 4)
    }
}

// MARK: - One ping for both checks (P2.2)

final class SharedPingTests: XCTestCase {
    /// With the 5 s heartbeat on, Auto on BLE with data flowing: the D18 latency probe pings
    /// every 5 s and its answer covers the heartbeat's interval, so the heartbeat sends nothing
    /// (12 pings a minute instead of 24). Idle, the probe stops and the heartbeat alone pings;
    /// since the idle pass its own pong covers the next interval too, so it pings every 10 s.
    func testOnePingServesBothTheHeartbeatAndTheLatencyProbe() {
        var configuration = SessionConfiguration()
        configuration.recovery = RecoverySettings(heartbeat: .every5s)
        var coordinator = TransportCoordinator(machine: makeMachine(mode: .bluetoothOnly, configuration: configuration),
                                               random: FixedRandom(value: 0.5))
        var pending: TimeInterval?
        var heartbeatPings = 0
        var probePings = 0
        func take(_ effects: [SessionEffect], at time: TimeInterval) {
            var answers: [ControlPing] = []
            for effect in effects {
                switch effect {
                case .wake(let at):
                    pending = at
                case .send(.ping(let ping)):
                    if ping.id & ControlHeartbeat.identifierBase != 0 { heartbeatPings += 1 } else { probePings += 1 }
                    answers.append(ping)
                default:
                    break
                }
            }
            // Answered at once, but after this event's own effects, as a radio round trip would be:
            // since the idle pass a pong can move the wake later, and an answer handled inside the
            // loop would let this event's earlier wake replace it.
            for ping in answers { take(coordinator.handle(.received(.pong(ping)), now: time), at: time) }
        }
        func advance(to time: TimeInterval) {
            while let at = pending, at <= time {
                pending = nil
                take(coordinator.handle(.tick, now: at), at: at)
            }
        }
        func post(_ event: SessionEvent, at time: TimeInterval) {
            advance(to: time)
            take(coordinator.handle(event, now: time), at: time)
        }
        post(.bluetoothChanged(.poweredOn), at: 0)
        post(.userConnect(phone), at: 0)
        post(.controlConnected(phone), at: 0)
        post(.peerAuthenticated(phone), at: 0)
        post(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), at: 0)
        post(.received(.capabilities(CapabilityAdvert(dataTransports: allWireless))), at: 0)
        guard let first = coordinator.machine.pendingProposal else { return XCTFail("no proposal") }
        post(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), at: 0)
        post(.dataReady(.bluetooth), at: 0)
        post(.userSelectMode(.auto), at: 0)
        XCTAssertEqual(coordinator.status, .online(.bluetooth))

        var bytes: UInt64 = 0
        for second in 1...60 {
            bytes += 5_000  // flowing, below the promotion rate
            advance(to: TimeInterval(second))
            take(coordinator.record(DemandReading(time: TimeInterval(second), bytesFromApps: bytes, bytesForApps: 0)).effects,
                 at: TimeInterval(second))
        }
        XCTAssertEqual(coordinator.status, .online(.bluetooth))
        XCTAssertEqual(probePings, 12, "the probe pings every 5 s while BLE data flows")
        XCTAssertEqual(heartbeatPings, 0, "every heartbeat interval already had a probe answer")

        for second in 61...120 {
            advance(to: TimeInterval(second))
            take(coordinator.record(DemandReading(time: TimeInterval(second), bytesFromApps: bytes, bytesForApps: 0)).effects,
                 at: TimeInterval(second))
        }
        XCTAssertEqual(probePings, 12, "no probe while BLE carries no data")
        // Idle pass: pings at 65, 75, ..., 115; each pong covers the interval after it (was 12, one
        // ping per interval). The loss bound is unchanged.
        XCTAssertEqual(heartbeatPings, 6, "the heartbeat alone checks control: one ping every other interval")
        XCTAssertEqual(coordinator.machine.heartbeatLosses, 0)
    }

    func testAProbeAnswerStandsInForOneHeartbeatInterval() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        beat.notePong(now: 2)
        // Idle pass: the due time at 5 can do nothing, so it is not woken for (was `.wait` at 5);
        // the poll at 10 applies it, then pings as before.
        XCTAssertEqual(beat.nextDue, 10)
        XCTAssertEqual(beat.poll(now: 5, mayPing: true), .none, "answered at 2: no ping and no wake at 5")
        XCTAssertEqual(beat.poll(now: 10, mayPing: true), .send(ControlPing(id: 0x8000_0000), wakeAt: 15),
                       "nothing since: the heartbeat pings again")
        XCTAssertEqual(beat.misses, 2, "the due times at 5 and 10 both counted")
        beat.noteInbound(now: 11)
        XCTAssertEqual(beat.poll(now: 15, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 20),
                       "other messages reset the misses but do not replace the ping")
        XCTAssertEqual(beat.pingsSent, 2)
        beat.stop()
        beat.notePong(now: 21)
        XCTAssertFalse(beat.answeredThisInterval, "a stopped heartbeat notes nothing")
    }
}

// MARK: - A session that gave up samples at the unattended interval (R4, D28)
//
// Once control recovery is spent the Mac's session is `offline(.controlLost)` but still started,
// and its sampler used to wake every 4 s until Disconnect. With nothing to sample, the
// recommended interval is now the D28 unattended interval (30 s, as the iPhone with no client).

final class GaveUpSamplingTests: XCTestCase {
    private var now: TimeInterval = 0

    private func quiet(_ time: TimeInterval) -> DemandReading {
        DemandReading(time: time, bytesFromApps: 0, bytesForApps: 0)
    }

    /// The ConnectDeadlineTests script with one recovery attempt: connect at 0, the attempt stops at
    /// 30, recovery connects at 31 and stops at 61, then the session has given up.
    func testASessionThatGaveUpSamplesAtTheUnattendedInterval() {
        XCTAssertEqual(DemandMeterConfiguration.unattendedInterval, 30)
        var configuration = SessionConfiguration()
        configuration.controlRecoveryAttempts = 1
        var coordinator = TransportCoordinator(machine: makeMachine(configuration: configuration), random: FixedRandom(value: 0.5))
        _ = coordinator.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = coordinator.handle(.userConnect(phone), now: 0)
        XCTAssertFalse(coordinator.isWaitingForUser)
        XCTAssertEqual(coordinator.recommendedSampleInterval(now: 0), 1, "connecting: a path may come up soon")
        _ = coordinator.handle(.tick, now: 30)
        XCTAssertFalse(coordinator.isWaitingForUser, "a recovery attempt is due")
        _ = coordinator.handle(.tick, now: 31)
        XCTAssertFalse(coordinator.isWaitingForUser, "connecting again")
        XCTAssertEqual(coordinator.handle(.tick, now: 61), [.disconnectControl])
        XCTAssertEqual(coordinator.status, .offline(.controlLost))
        XCTAssertTrue(coordinator.machine.isStarted)
        XCTAssertTrue(coordinator.isWaitingForUser)

        // Readings 30 s apart: each starts a new baseline, so no rate spans the gap and nothing moves.
        var time: TimeInterval = 61
        for _ in 0..<4 {
            XCTAssertEqual(coordinator.recommendedSampleInterval(now: time), DemandMeterConfiguration.unattendedInterval)
            let step = coordinator.record(quiet(time))
            XCTAssertNil(step.measurement)
            XCTAssertEqual(step.effects, [])
            time += coordinator.recommendedSampleInterval(now: time)
        }
        XCTAssertEqual(time, 61 + 4 * 30)
        XCTAssertEqual(coordinator.meter.gaps, 3)

        // Connect starts over; the app restarts its sampler and the meter, as for a new session.
        _ = coordinator.handle(.userConnect(phone), now: time)
        coordinator.resetDemand()
        XCTAssertFalse(coordinator.isWaitingForUser)
        XCTAssertEqual(coordinator.recommendedSampleInterval(now: time), 1)
    }

    /// The gateway said goodbye: offline with nothing open and nothing due, until Connect.
    func testAStoppedGatewayAlsoWaitsForTheUser() {
        var coordinator = TransportCoordinator(machine: onlineMachine(), random: FixedRandom(value: 0.5))
        XCTAssertFalse(coordinator.isWaitingForUser)
        _ = coordinator.handle(.received(.goodbye), now: 5)
        XCTAssertEqual(coordinator.status, .offline(.gatewayStopped))
        XCTAssertTrue(coordinator.isWaitingForUser)
        XCTAssertEqual(coordinator.recommendedSampleInterval(now: 5), DemandMeterConfiguration.unattendedInterval)
    }

    /// Live data in its grace window, and an offline status with control up, still sample at the
    /// usual intervals: data may be flowing, or control may move it at any time.
    func testRecoveryWithLiveDataAndOfflineWithControlUpKeepTheUsualIntervals() {
        var recovering = TransportCoordinator(machine: onlineMachine(), random: FixedRandom(value: 0.5))
        _ = recovering.handle(.controlLost, now: 10)
        XCTAssertEqual(recovering.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1))
        XCTAssertFalse(recovering.isWaitingForUser)
        XCTAssertLessThanOrEqual(recovering.recommendedSampleInterval(now: 10), recovering.meter.configuration.idleInterval)

        var noCellular = TransportCoordinator(machine: onlineMachine(), random: FixedRandom(value: 0.5))
        _ = noCellular.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: false))), now: 1)
        XCTAssertEqual(noCellular.status, .offline(.noCellular))
        XCTAssertFalse(noCellular.isWaitingForUser)
        XCTAssertLessThanOrEqual(noCellular.recommendedSampleInterval(now: 1), noCellular.meter.configuration.idleInterval)

        var stopped = TransportCoordinator(machine: makeMachine(), random: FixedRandom(value: 0.5))
        XCTAssertFalse(stopped.isWaitingForUser, "not started: the app does not sample at all")
        _ = stopped.handle(.bluetoothChanged(.poweredOn), now: 0)
        XCTAssertFalse(stopped.isWaitingForUser)
    }

    /// Through the driver, as the Mac asks it after each reading.
    func testTheDriverRecommendsTheUnattendedIntervalOnceRecoveryIsSpent() {
        var configuration = SessionConfiguration()
        configuration.controlRecoveryAttempts = 1
        let control = FakeControl(), data = FakeData(), scheduler = FakeScheduler()
        let driver = SessionDriver(machine: makeMachine(configuration: configuration), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: scheduler, clock: { [unowned self] in self.now })
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        XCTAssertEqual(driver.recommendedSampleInterval, 1)
        scheduler.run(until: 100) { self.now = $0 }
        XCTAssertEqual(driver.status, .offline(.controlLost))
        XCTAssertTrue(scheduler.pending.isEmpty, "given up: the machine asks for no wake (D26)")
        XCTAssertEqual(driver.recommendedSampleInterval, DemandMeterConfiguration.unattendedInterval)
        driver.post(.userConnect(phone))
        XCTAssertEqual(driver.status, .connectingControl)
        XCTAssertEqual(driver.recommendedSampleInterval, 1)
    }
}
