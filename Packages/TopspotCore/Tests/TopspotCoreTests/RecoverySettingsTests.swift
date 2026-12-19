import Foundation
import XCTest
import TopspotCore

// W2.3: recovery variant switches (docs/RECOVERY.md). Logic only, fake clocks throughout.

// MARK: - Settings, labels, validation, encoding

final class RecoverySettingsTests: XCTestCase {
    func testDefaultIsTheControlEverywhere() {
        XCTAssertEqual(RecoverySettings(), .control)
        XCTAssertTrue(RecoverySettings.control.isControl)
        XCTAssertEqual(RecoverySettings.control.strategy, .control)
        XCTAssertEqual(RecoverySettings.control.label, "control")
        XCTAssertTrue(RecoverySettings.control.changedVariables.isEmpty)
        XCTAssertEqual(SessionConfiguration().recovery, .control)
        XCTAssertNoThrow(try RecoverySettings.control.validate())
    }

    func testOneSettingPerVariantWithStableLabels() {
        XCTAssertEqual(RecoverySettings.known.map(\.label),
                       ["control", "hb5", "hb15", "hb30", "hb60", "listener", "rediscovery", "bleTrigger", "warmSession"])
        XCTAssertEqual(Set(RecoverySettings.known).count, RecoverySettings.known.count)
        for (settings, strategy) in zip(RecoverySettings.known.dropFirst(), RecoveryExperiment.Strategy.variants) {
            XCTAssertEqual(settings, RecoverySettings(strategy: strategy))
            XCTAssertEqual(settings.strategy, strategy)
            XCTAssertEqual(settings.label, strategy.token)
            XCTAssertEqual(settings.changedVariables.count, 1)
            XCTAssertEqual(RecoverySettings(label: settings.label), settings)
        }
        let trial = RecoveryExperiment(strategy: RecoveryExperiment.Strategy(heartbeat: .every30s), lifecycle: .lockIdle)
        XCTAssertEqual(trial.settings.heartbeat, .every30s)
        XCTAssertEqual(trial.settings.label, "hb30")
    }

    func testValidationRefusesMixesAndUnimplementedSwitches() {
        let mixed = RecoverySettings(heartbeat: .every15s, selectiveRediscovery: true)
        XCTAssertEqual(mixed.label, "hb15+rediscovery")
        XCTAssertEqual(mixed.validationErrors, [.changesMoreThanOneVariable([.heartbeat, .selectiveRediscovery])])
        XCTAssertNil(RecoverySettings(label: mixed.label), "combinations are never parsed")
        let warm = RecoverySettings(warmAuthenticatedSession: true)
        XCTAssertEqual(warm.validationErrors, [.notImplemented(.warmAuthenticatedSession)])
        XCTAssertThrowsError(try warm.validate())
        for settings in RecoverySettings.known where settings != warm {
            XCTAssertTrue(settings.isValid, settings.label)
        }
    }

    func testDebugSettingFallsBackToTheControl() {
        XCTAssertEqual(RecoverySettings.debugSettingKey, "TopspotRecoveryVariant")
        XCTAssertEqual(RecoverySettings.fromDebugSetting(nil), .control)
        XCTAssertEqual(RecoverySettings.fromDebugSetting(""), .control)
        XCTAssertEqual(RecoverySettings.fromDebugSetting("bogus"), .control)
        XCTAssertEqual(RecoverySettings.fromDebugSetting("hb15+listener"), .control, "no unplanned mixes")
        XCTAssertEqual(RecoverySettings.fromDebugSetting("warmSession"), .control, "not implemented, so not run")
        XCTAssertEqual(RecoverySettings.fromDebugSetting("HB15"), .control, "labels are exact")
        XCTAssertEqual(RecoverySettings.fromDebugSetting(" hb15\n"), RecoverySettings(heartbeat: .every15s))
        XCTAssertEqual(RecoverySettings.fromDebugSetting("bleTrigger"), RecoverySettings(bleTriggeredReconnection: true))
        XCTAssertEqual(RecoverySettings.fromDebugSetting("control"), .control)
    }

    func testVersionedEncodingRoundTripsAndRefusesUnknownValues() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let control = String(decoding: try encoder.encode(RecoverySettings.control), as: UTF8.self)
        XCTAssertEqual(control, #"{"bleTrigger":false,"listener":false,"rediscovery":false,"version":1,"warmSession":false}"#)
        let hb = String(decoding: try encoder.encode(RecoverySettings(heartbeat: .every60s)), as: UTF8.self)
        XCTAssertTrue(hb.contains(#""heartbeatSeconds":60"#))
        for settings in RecoverySettings.known + [RecoverySettings(heartbeat: .every5s, bleTriggeredReconnection: true)] {
            let data = try encoder.encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(RecoverySettings.self, from: data), settings)
        }
        XCTAssertEqual(try JSONDecoder().decode(RecoverySettings.self, from: Data(#"{"version":1}"#.utf8)), .control)
        XCTAssertThrowsError(try JSONDecoder().decode(RecoverySettings.self, from: Data(#"{"version":2}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(RecoverySettings.self, from: Data(#"{}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(RecoverySettings.self,
                                                      from: Data(#"{"version":1,"heartbeatSeconds":7}"#.utf8)))
    }

    func testLabelIsRecordedAsASafeTraceLine() {
        var recorder = TraceRecorder(origin: 0)
        for settings in RecoverySettings.known + [RecoverySettings(heartbeat: .every60s, recreateListenerOnConfirmedFailure: true,
                                                                   selectiveRediscovery: true, bleTriggeredReconnection: true,
                                                                   warmAuthenticatedSession: true)] {
            recorder.record(.recovery(settings), now: 1)
        }
        recorder.record(.heartbeat(interval: 15), now: 2)
        let lines = recorder.exportJSONLines().split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, RecoverySettings.known.count + 2)
        XCTAssertEqual(recorder.all.first, TraceEntry(t: 1, kind: "recovery", value: "control"))
        XCTAssertEqual(recorder.all[2], TraceEntry(t: 1, kind: "recovery", value: "hb15"))
        for line in lines {
            XCTAssertNil(TraceReport.rejectionReason(forLine: line), line)
        }
        let parsed = TraceAnalysis.parse(jsonLines: recorder.exportJSONLines())
        XCTAssertEqual(parsed.malformedLines, 0)
    }

    // MARK: Adapter plans

    func testControlConnectPlan() {
        XCTAssertEqual(RecoverySettings.control.controlConnectPlan(hasKnownGateway: true), .scan)
        XCTAssertEqual(RecoverySettings.control.controlConnectPlan(hasKnownGateway: false), .scan)
        let selective = RecoverySettings(selectiveRediscovery: true)
        XCTAssertEqual(selective.controlConnectPlan(hasKnownGateway: false), .scan)
        XCTAssertEqual(selective.controlConnectPlan(hasKnownGateway: true),
                       .reconnectKnown(fallbackAfter: RecoverySettings.knownGatewayFallback))
        XCTAssertEqual(RecoverySettings.knownGatewayFallback, 10)
        for settings in RecoverySettings.known where !settings.selectiveRediscovery {
            XCTAssertEqual(settings.controlConnectPlan(hasKnownGateway: true), .scan, settings.label)
        }
    }

    func testListenerPlanIsTodaysBehaviourUnlessSwitchedOn() {
        let states = [false, true].flatMap { running in
            [false, true].flatMap { same in
                [false, true].map { PeerWiFiListenerState(running: running, sameControlSession: same, controlAuthenticated: $0) }
            }
        }
        for settings in RecoverySettings.known where !settings.recreateListenerOnConfirmedFailure {
            for state in states {
                XCTAssertEqual(settings.peerWiFiListenerOnOpen(state), .start, "\(settings.label) \(state)")
                XCTAssertEqual(settings.peerWiFiListenerOnClose(state), .stop, "\(settings.label) \(state)")
            }
        }
        let listener = RecoverySettings(recreateListenerOnConfirmedFailure: true)
        for state in states {
            let keep = state.running && state.sameControlSession && state.controlAuthenticated
            XCTAssertEqual(listener.peerWiFiListenerOnOpen(state), keep ? .reuse : .start, "\(state)")
            XCTAssertEqual(listener.peerWiFiListenerOnClose(state), keep ? .keep : .stop, "\(state)")
        }
    }
}

// MARK: - Heartbeat

final class ControlHeartbeatTests: XCTestCase {
    func testIntervalIsSanitized() {
        XCTAssertEqual(ControlHeartbeat(interval: 15).interval, 15)
        XCTAssertEqual(ControlHeartbeat(interval: 0).interval, 5)
        XCTAssertEqual(ControlHeartbeat(interval: .nan).interval, 5)
        XCTAssertEqual(ControlHeartbeat(interval: .infinity).interval, 5)
        XCTAssertEqual(ControlHeartbeat(interval: 10_000).interval, 3600)
        XCTAssertEqual(ControlHeartbeat(interval: 5, missBudget: 0).missBudget, 1)
        XCTAssertEqual(ControlHeartbeat(interval: 5).lossBound, 20)
        XCTAssertEqual(ControlHeartbeat(interval: 60).lossBound, 240)
    }

    func testStoppedHeartbeatDoesNothing() {
        var beat = ControlHeartbeat(interval: 5)
        XCTAssertEqual(beat.poll(now: 100, mayPing: true), .none)
        beat.noteInbound(now: 100)
        XCTAssertEqual(beat.misses, 0)
        XCTAssertEqual(beat.start(now: 0), 5)
        beat.stop()
        XCTAssertEqual(beat.poll(now: 100, mayPing: true), .none)
        XCTAssertEqual(beat.pingsSent, 0)
    }

    func testSilenceIsDeclaredLostAfterTheBudget() {
        var beat = ControlHeartbeat(interval: 5)
        XCTAssertEqual(beat.start(now: 0), 5)
        XCTAssertEqual(beat.poll(now: 4.9, mayPing: true), .none, "not yet due")
        XCTAssertEqual(beat.poll(now: 5, mayPing: true), .send(ControlPing(id: 0x8000_0000), wakeAt: 10))
        XCTAssertEqual(beat.poll(now: 10, mayPing: true), .send(ControlPing(id: 0x8000_0001), wakeAt: 15))
        XCTAssertEqual(beat.poll(now: 15, mayPing: true), .send(ControlPing(id: 0x8000_0002), wakeAt: 20))
        XCTAssertEqual(beat.misses, 3)
        XCTAssertEqual(beat.poll(now: 19.9, mayPing: true), .none)
        XCTAssertEqual(beat.poll(now: 20, mayPing: true), .controlLost, "lost at (budget + 1) x interval")
        XCTAssertFalse(beat.isRunning)
        XCTAssertEqual(beat.poll(now: 25, mayPing: true), .none)
        XCTAssertEqual(beat.pingsSent, 3)
    }

    func testAnyInboundMessageResetsTheMisses() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        _ = beat.poll(now: 5, mayPing: true)
        _ = beat.poll(now: 10, mayPing: true)
        beat.noteInbound(now: 12)
        XCTAssertEqual(beat.misses, 0)
        // Last message at 12: loss no later than 12 + 20.
        var lostAt: TimeInterval?
        var time: TimeInterval = 15
        while lostAt == nil && time <= 40 {
            if beat.poll(now: time, mayPing: true) == .controlLost { lostAt = time }
            time += 5
        }
        XCTAssertEqual(lostAt, 30)
        XCTAssertLessThanOrEqual(lostAt! - 12, beat.lossBound)
    }

    func testIntervalsCountBeforeTheAdvertWithoutPinging() {
        var beat = ControlHeartbeat(interval: 30)
        _ = beat.start(now: 100)
        XCTAssertEqual(beat.poll(now: 130, mayPing: false), .wait(wakeAt: 160))
        XCTAssertEqual(beat.poll(now: 160, mayPing: false), .wait(wakeAt: 190))
        XCTAssertEqual(beat.poll(now: 190, mayPing: false), .wait(wakeAt: 220))
        XCTAssertEqual(beat.poll(now: 220, mayPing: false), .controlLost)
        XCTAssertEqual(beat.pingsSent, 0)
    }

    func testALateWakeSendsOnePingNotABurst() {
        var beat = ControlHeartbeat(interval: 5)
        _ = beat.start(now: 0)
        // The process was suspended for a minute: one ping, one miss, not twelve.
        XCTAssertEqual(beat.poll(now: 60, mayPing: true), .send(ControlPing(id: 0x8000_0000), wakeAt: 65))
        XCTAssertEqual(beat.misses, 1)
        XCTAssertEqual(beat.poll(now: 60, mayPing: true), .none)
    }
}

// MARK: - Session machine: every switch off is today's behaviour

final class RecoverySwitchMachineTests: XCTestCase {
    private typealias Step = (time: TimeInterval, event: SessionEvent, expected: [SessionEffect])

    private static let peerAdvert = CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi])

    private func step(_ time: TimeInterval, _ event: SessionEvent, _ expected: [SessionEffect]) -> Step {
        (time: time, event: event, expected: expected)
    }

    private func configuration(_ settings: RecoverySettings) -> SessionConfiguration {
        var configuration = SessionConfiguration()
        configuration.recovery = settings
        return configuration
    }

    /// Runs a script and checks each step's effects against the expected list.
    private func replay(_ steps: [Step], mode: DataMode, settings: RecoverySettings,
                        file: StaticString = #filePath, line: UInt = #line) -> Machine {
        var machine = makeMachine(mode: mode, configuration: configuration(settings))
        for (index, step) in steps.enumerated() {
            let effects = machine.handle(step.event, now: step.time)
            XCTAssertEqual(effects, step.expected, "\(settings.label) step \(index): \(step.event)", file: file, line: line)
        }
        return machine
    }

    /// Peer Wi-Fi only: online, the link fails, a timed retry is rejected, BLE control drops and
    /// recovers, and the user disconnects. Expected effects are those of the machine before the
    /// W2.3 switches existed (derived from SessionMachine at 4109208, plus the D1.5 setup-deadline
    /// wake when a path is accepted and the D1.6 authentication, proposal answer and connection
    /// wakes). Since P2.2 each step requests at most one wake, for the earliest deadline; this
    /// script's wakes are unchanged by that. Each connection attempt requests its 30 s connection
    /// deadline (D1.6) when nothing earlier is pending.
    private var peerWiFiOnlyScript: [Step] {
        let caps = SessionEffect.send(.capabilities(CapabilityAdvert(dataTransports: everything)))
        let settings = SessionEffect.send(.settings(SessionSettings(mode: .peerWiFiOnly)))
        return [
            step(0, .bluetoothChanged(.poweredOn), []),
            step(0, .userConnect(phone), [.connectControl(phone), .wake(at: 30)]),
            step(0, .controlConnected(phone), [.authenticate(phone), .wake(at: 10)]),
            step(0, .peerAuthenticated(phone), [caps, settings]),
            step(0, .received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), []),
            step(0, .received(.capabilities(Self.peerAdvert)),
             [.send(.proposeMode(ModeProposal(id: 1, mode: .peerWiFiOnly, transport: .peerWiFi))), .wake(at: 10)]),
            step(1, .received(.modeDecision(ModeDecision(proposalID: 1, accepted: true))), [.openData(.peerWiFi), .wake(at: 21)]),
            step(2, .dataReady(.peerWiFi), []),
            step(3, .received(.pong(ControlPing(id: 7))), []),
            step(3, .received(.gatewayDemand(GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 0,
                                                             bytesFromInternet: 10, spanMilliseconds: 0))), []),
            step(4, .dataFailed(.peerWiFi), [.wake(at: 5)]),
            step(5, .tick, [.send(.proposeMode(ModeProposal(id: 2, mode: .peerWiFiOnly, transport: .peerWiFi))), .wake(at: 15)]),
            step(5, .received(.modeDecision(ModeDecision(proposalID: 2, accepted: false, reason: "busy"))), []),
            step(6, .controlLost, [.wake(at: 7)]),
            step(7, .tick, [.connectControl(phone), .wake(at: 37)]),
            step(7, .controlConnected(phone), [.authenticate(phone), .wake(at: 17)]),
            step(8, .peerAuthenticated(phone), [caps, settings]),
            step(8, .received(.capabilities(Self.peerAdvert)), []),
            step(9, .userDisconnect, [.send(.goodbye), .disconnectControl]),
        ]
    }

    /// Auto: online on peer Wi-Fi, BLE control drops with data flowing, recovers inside the grace
    /// window, the stale grace wake finds nothing to do, and the user disconnects. P2.2: the loss
    /// requests only the recovery wake at 11; the grace wake at 40 is requested by the tick that
    /// starts the recovery, when it becomes the earliest deadline (the attempt's D1.6 connection
    /// deadline at 41 is later). The first attempt requests its connection deadline at 30.
    private var autoScript: [Step] {
        let caps = SessionEffect.send(.capabilities(CapabilityAdvert(dataTransports: everything)))
        let settings = SessionEffect.send(.settings(SessionSettings(mode: .auto)))
        return [
            step(0, .bluetoothChanged(.poweredOn), []),
            step(0, .userConnect(phone), [.connectControl(phone), .wake(at: 30)]),
            step(0, .controlConnected(phone), [.authenticate(phone), .wake(at: 10)]),
            step(0, .peerAuthenticated(phone), [caps, settings]),
            step(0, .received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), []),
            step(0, .received(.capabilities(Self.peerAdvert)),
             [.send(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), .wake(at: 10)]),
            step(1, .received(.modeDecision(ModeDecision(proposalID: 1, accepted: true))), [.openData(.peerWiFi), .wake(at: 21)]),
            step(2, .dataReady(.peerWiFi), []),
            step(10, .controlLost, [.wake(at: 11)]),
            step(11, .tick, [.connectControl(phone), .wake(at: 40)]),
            step(11, .controlConnected(phone), [.authenticate(phone), .wake(at: 21)]),
            step(12, .peerAuthenticated(phone), [caps, settings]),
            step(12, .received(.capabilities(Self.peerAdvert)), []),
            step(40, .tick, []),
            step(41, .userDisconnect, [.send(.goodbye), .closeData(.peerWiFi), .disconnectControl]),
        ]
    }

    func testDefaultSettingsReplayTodaysEffectsExactly() {
        let first = replay(peerWiFiOnlyScript, mode: .peerWiFiOnly, settings: .control)
        XCTAssertEqual(first.status, .stopped)
        let second = replay(autoScript, mode: .auto, settings: SessionConfiguration().recovery)
        XCTAssertEqual(second.status, .stopped)
        XCTAssertEqual(second.heartbeatLosses, 0)
        XCTAssertEqual(second.heartbeatPingsSent, 0)
    }

    /// Listener recreation, selective rediscovery and the warm-session flag are adapter
    /// behaviour: the machine's effects are the control's, step for step.
    func testAdapterOnlySwitchesLeaveTheMachineUnchanged() {
        let adapterOnly = [RecoverySettings(recreateListenerOnConfirmedFailure: true),
                           RecoverySettings(selectiveRediscovery: true),
                           RecoverySettings(warmAuthenticatedSession: true)]
        for settings in adapterOnly {
            _ = replay(peerWiFiOnlyScript, mode: .peerWiFiOnly, settings: settings)
            _ = replay(autoScript, mode: .auto, settings: settings)
        }
    }

    /// BLE-triggered reconnection changes only what the first advert after re-authentication
    /// does when no usable path is up: it tries the failed transport again at once.
    func testBLETriggeredReconnectionRetriesDataFromTheAdvert() {
        var steps = peerWiFiOnlyScript
        let index = 17
        guard case .received(.capabilities) = steps[index].event else { return XCTFail("script changed") }
        steps[index].expected = [.send(.proposeMode(ModeProposal(id: 3, mode: .peerWiFiOnly, transport: .peerWiFi))),
                                 .wake(at: 18)]
        let machine = replay(steps, mode: .peerWiFiOnly, settings: RecoverySettings(bleTriggeredReconnection: true))
        XCTAssertEqual(machine.status, .stopped)
        // With a usable path up, the advert after re-authentication changes nothing.
        _ = replay(autoScript, mode: .auto, settings: RecoverySettings(bleTriggeredReconnection: true))
    }

    func testBLETriggerIsUsedOncePerAuthentication() {
        var machine = makeMachine(mode: .peerWiFiOnly, configuration: configuration(RecoverySettings(bleTriggeredReconnection: true)))
        _ = machine.establishControl(peerTransports: [.bluetooth, .peerWiFi])
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: 1, accepted: false, reason: nil))), now: 1)
        XCTAssertEqual(machine.status, .offline(.peerRejectedMode(nil)))
        // A later advert on the same authenticated link (the gateway's transports changed) is not
        // a new trigger: the rejected transport stays excluded, as in the control.
        let again = machine.handle(.received(.capabilities(Self.peerAdvert)), now: 2)
        XCTAssertTrue(proposals(again).isEmpty)
        // A new authentication arms it once more.
        _ = machine.handle(.controlLost, now: 3)
        _ = machine.handle(.tick, now: 4)
        _ = machine.handle(.controlConnected(phone), now: 4)
        _ = machine.handle(.peerAuthenticated(phone), now: 4)
        let retried = machine.handle(.received(.capabilities(Self.peerAdvert)), now: 4)
        XCTAssertEqual(proposals(retried).map(\.transport), [.peerWiFi])
        XCTAssertNotNil(machine.pendingProposal)
    }

    // MARK: Heartbeat in the machine

    private func onlineWithHeartbeat(_ heartbeat: RecoveryExperiment.Heartbeat,
                                     features: ControlFeatures = .supported) -> (machine: Machine, authenticated: [SessionEffect]) {
        var machine = makeMachine(mode: .auto, configuration: configuration(RecoverySettings(heartbeat: heartbeat)))
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        let authenticated = machine.handle(.peerAuthenticated(phone), now: 0)
        _ = machine.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: 0)
        let advert = CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi], features: features)
        _ = machine.handle(.received(.capabilities(advert)), now: 0)
        _ = machine.acceptPendingAndReady(now: 1)
        return (machine: machine, authenticated: authenticated)
    }

    func testHeartbeatPingsOverSealedControlAndDeclaresSilenceLost() {
        let online = onlineWithHeartbeat(.every5s)
        var machine = online.machine
        XCTAssertEqual(online.authenticated.last, .wake(at: 5), "the first heartbeat is scheduled at authentication")
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        XCTAssertEqual(machine.handle(.tick, now: 5), [.send(.ping(ControlPing(id: 0x8000_0000))), .wake(at: 10)])
        XCTAssertEqual(machine.handle(.received(.pong(ControlPing(id: 0x8000_0000))), now: 6), [])
        XCTAssertEqual(machine.handle(.tick, now: 10), [.send(.ping(ControlPing(id: 0x8000_0001))), .wake(at: 15)])
        XCTAssertEqual(machine.handle(.tick, now: 15), [.send(.ping(ControlPing(id: 0x8000_0002))), .wake(at: 20)])
        XCTAssertEqual(machine.handle(.tick, now: 20), [.send(.ping(ControlPing(id: 0x8000_0003))), .wake(at: 25)])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        // Nothing from the peer since 6: lost at 25, within 6 + 20. Live data keeps the usual
        // 30 s grace and recovery starts at once, exactly as for a radio loss. One wake: the
        // recovery at 26 comes before the grace window's end at 55.
        XCTAssertEqual(machine.handle(.tick, now: 25), [.disconnectControl, .wake(at: 26)])
        XCTAssertEqual(machine.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1))
        XCTAssertEqual(machine.heartbeatLosses, 1)
        XCTAssertEqual(machine.heartbeatPingsSent, 4)
        XCTAssertFalse(machine.peerMessagesAccepted)
        // No heartbeat while control is down: the next tick only reconnects, and the grace
        // window's end is now the earliest deadline.
        XCTAssertEqual(machine.handle(.tick, now: 26), [.connectControl(phone), .wake(at: 55)])
        XCTAssertEqual(machine.heartbeatPingsSent, 4)
        // The grace window still closes live data at 55 if control has not authenticated again;
        // the attempt started at 26 is still open, so its D1.6 connection deadline at 56 is next.
        XCTAssertEqual(machine.handle(.tick, now: 55), [.closeData(.peerWiFi), .wake(at: 56)])
    }

    func testAnyMessageFromThePeerKeepsControlAlive() {
        var machine = onlineWithHeartbeat(.every5s).machine
        // A message every 4 s, a tick every second: never a whole silent interval.
        for second in 2...200 {
            let time = TimeInterval(second)
            if second % 4 == 0 {
                _ = machine.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: time)
            }
            _ = machine.handle(.tick, now: time)
        }
        XCTAssertEqual(machine.heartbeatLosses, 0)
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        XCTAssertGreaterThan(machine.heartbeatPingsSent, 0)
    }

    func testNoPingToAGatewayWithoutTheFeature() {
        var machine = onlineWithHeartbeat(.every5s, features: []).machine
        for second in stride(from: 5, through: 300, by: 5) {
            let effects = machine.handle(.tick, now: TimeInterval(second))
            XCTAssertFalse(effects.contains { if case .send(.ping) = $0 { return true } else { return false } })
        }
        XCTAssertEqual(machine.heartbeatLosses, 0)
        XCTAssertEqual(machine.heartbeatPingsSent, 0)
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    func testSilenceBeforeTheAdvertIsCaughtWithoutPinging() {
        var machine = makeMachine(mode: .auto, configuration: configuration(RecoverySettings(heartbeat: .every15s)))
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        XCTAssertEqual(machine.handle(.peerAuthenticated(phone), now: 0).last, .wake(at: 15))
        XCTAssertEqual(machine.handle(.tick, now: 15), [.wake(at: 30)])
        XCTAssertEqual(machine.handle(.tick, now: 30), [.wake(at: 45)])
        XCTAssertEqual(machine.handle(.tick, now: 45), [.wake(at: 60)])
        XCTAssertEqual(machine.handle(.tick, now: 60), [.disconnectControl, .wake(at: 61)])
        XCTAssertEqual(machine.heartbeatPingsSent, 0)
        XCTAssertEqual(machine.heartbeatLosses, 1)
    }

    func testHeartbeatNeverRunsWithoutAuthenticatedControl() {
        var settings = configuration(RecoverySettings(heartbeat: .every5s))
        // Longer than this test's 100 s, so it sees the heartbeat alone: with the default 10 s
        // authentication deadline (D1.6) the link would be dropped first (ControlDeadlineTests).
        settings.controlDeadlines.authentication = ControlDeadlines.maximum
        var machine = makeMachine(mode: .auto, configuration: settings)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        _ = machine.handle(.controlConnected(phone), now: 0)
        // Connected but not authenticated: ticks never ping and never declare loss.
        for second in stride(from: 5, through: 100, by: 5) {
            XCTAssertEqual(machine.handle(.tick, now: TimeInterval(second)), [])
        }
        _ = machine.handle(.peerAuthenticated(phone), now: 100)
        _ = machine.handle(.received(.capabilities(Self.peerAdvert)), now: 100)
        _ = machine.handle(.userDisconnect, now: 101)
        XCTAssertEqual(machine.handle(.tick, now: 105), [])
        XCTAssertEqual(machine.heartbeatPingsSent, 0)
    }
}

// MARK: - Through the driver: label and heartbeat loss in the trace

private final class RecoveryFakeControl: ControlLinkAdapter {
    var log: [String] = []
    var sent: [ControlMessage] = []
    func connectControl(to peer: PeerID) { log.append("connect") }
    func authenticate(_ peer: PeerID) { log.append("authenticate") }
    func disconnectControl() { log.append("disconnect") }
    func sendControl(_ bytes: Data) -> Bool {
        sent.append(try! ControlCodec.decode(bytes))
        return true
    }
}

private final class RecoveryFakeData: DataPathAdapter {
    func openData(_ kind: TransportKind) {}
    func closeData(_ kind: TransportKind) {}
}

private final class RecoveryFakeScheduler: WakeScheduler {
    var pending: [(TimeInterval, () -> Void)] = []
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) { pending.append((time, fire)) }
    func run(until time: TimeInterval, setClock: (TimeInterval) -> Void) {
        while let index = pending.indices.filter({ pending[$0].0 <= time }).min(by: { pending[$0].0 < pending[$1].0 }) {
            let (at, fire) = pending.remove(at: index)
            setClock(at)
            fire()
        }
        setClock(time)
    }
}

final class RecoverySwitchDriverTests: XCTestCase {
    private var now: TimeInterval = 0

    func testDriverRecordsTheLabelAtSessionStartAndTheHeartbeatLoss() {
        var configuration = SessionConfiguration()
        configuration.recovery = RecoverySettings(heartbeat: .every5s)
        let control = RecoveryFakeControl(), data = RecoveryFakeData(), scheduler = RecoveryFakeScheduler()
        let driver = SessionDriver(machine: makeMachine(configuration: configuration), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: scheduler, clock: { [unowned self] in self.now })
        var trace: [TraceEvent] = []
        driver.onTrace = { trace.append($0) }
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.userConnect(phone))  // already started: not a new session
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(try! ControlCodec.encode(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        XCTAssertEqual(trace.filter { if case .recovery = $0 { return true } else { return false } },
                       [.recovery(RecoverySettings(heartbeat: .every5s))])
        XCTAssertEqual(trace.first, .bluetooth(.poweredOn))

        // The gateway never answers: pings at 5, 10 and 15, loss at 20, reconnection at 21.
        scheduler.run(until: 30) { self.now = $0 }
        let pings = control.sent.compactMap { message -> UInt32? in
            if case .ping(let ping) = message { return ping.id }
            return nil
        }
        XCTAssertEqual(pings, [0x8000_0000, 0x8000_0001, 0x8000_0002])
        XCTAssertEqual(control.log, ["connect", "authenticate", "disconnect", "connect"])
        XCTAssertEqual(trace.filter { $0 == .heartbeat(interval: 5) }.count, 1)
        XCTAssertEqual(driver.machine.heartbeatLosses, 1)
    }

    func testControlDriverTracesOnlyTheControlLabel() {
        let control = RecoveryFakeControl(), data = RecoveryFakeData(), scheduler = RecoveryFakeScheduler()
        let driver = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5),
                                   control: control, data: data, scheduler: scheduler, clock: { [unowned self] in self.now })
        var trace: [TraceEvent] = []
        driver.onTrace = { trace.append($0) }
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(stranger))  // refused: no session, no label
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(try! ControlCodec.encode(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        scheduler.run(until: 120) { self.now = $0 }
        XCTAssertEqual(Array(trace.prefix(3)), [.bluetooth(.poweredOn), .recovery(.control), .proposal(.auto, .peerWiFi)])
        // D1.6: nothing answers, so each proposal is dropped at its answer deadline and the next
        // allowed transport, then a bounded data retry, is proposed. Still one label, no heartbeat.
        XCTAssertEqual(trace.filter { if case .recovery = $0 { return true } else { return false } }, [.recovery(.control)])
        XCTAssertFalse(trace.contains { if case .heartbeat = $0 { return true } else { return false } })
        XCTAssertGreaterThan(driver.machine.proposalTimeouts, 1)
        XCTAssertFalse(control.sent.contains { if case .ping = $0 { return true } else { return false } })
    }
}

// MARK: - Soak: every variant keeps the D03, D13, D16, D18 and D19 invariants

final class RecoveryVariantSoakTests: XCTestCase {
    private struct Run {
        var fingerprints: [[Int]] = []
        var pings = 0
        var losses = 0
        var online = 0
        var failures = 0
    }

    private static let firstSeed: UInt64 = 0x70F5_A000
    private static let seeds = 24

    private func fingerprint(_ stats: SoakStats) -> [Int] {
        [stats.messages, stats.proposals, stats.transitions, stats.onlineSteps, stats.usbOnlineSteps,
         stats.recoveringWithDataSteps, stats.policyPromotions, stats.policyDemotions, stats.graceCloses,
         stats.switches, stats.rejections]
    }

    private func soak(_ settings: RecoverySettings) -> Run {
        var run = Run()
        for index in 0..<Self.seeds {
            let world = SoakWorld(seed: Self.firstSeed + UInt64(index), family: .faults, recovery: settings, silentLinks: true)
            do {
                try world.run(steps: 200)
            } catch {
                run.failures += 1
                if run.failures <= 2 { XCTFail("\(settings.label): \(error)") }
            }
            run.fingerprints.append(fingerprint(world.stats))
            run.pings += world.coordinator.machine.heartbeatPingsSent
            run.losses += world.coordinator.machine.heartbeatLosses
            run.online += world.stats.onlineSteps
        }
        return run
    }

    func testEveryVariantKeepsEveryInvariantWithSilentLinks() {
        let control = soak(.control)
        XCTAssertEqual(control.failures, 0)
        XCTAssertEqual(control.pings, 0)
        XCTAssertEqual(control.losses, 0)
        XCTAssertGreaterThan(control.online, 0, "the soak reached online states")
        for settings in RecoverySettings.known.dropFirst() {
            let run = soak(settings)
            XCTAssertEqual(run.failures, 0, settings.label)
            XCTAssertGreaterThan(run.online, 0, settings.label)
            if settings.heartbeat != nil {
                XCTAssertGreaterThan(run.pings, 0, "\(settings.label) sent heartbeats")
            } else {
                XCTAssertEqual(run.pings, 0, settings.label)
                XCTAssertEqual(run.losses, 0, settings.label)
            }
            if settings.heartbeat == .every5s {
                XCTAssertGreaterThan(run.losses, 0, "silent links were declared lost")
            }
            if settings.heartbeat == nil && !settings.bleTriggeredReconnection {
                // Adapter-only switches: the two-ended world is identical to the control's.
                XCTAssertEqual(run.fingerprints, control.fingerprints, settings.label)
            }
        }
    }
}
