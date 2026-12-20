import Foundation
import XCTest
import TopspotCore

// Q1 coverage: branches the rest of the suite does not reach in Backoff.swift, SessionDriver.swift,
// RouteJournal.swift and TraceReport.swift. RouteJournal and TraceReport are exercised only through
// their public API, so a reorganisation of their internals keeps these tests valid. Every time is
// simulated; nothing reads a real clock, and the one system random source is only bounds-checked.

// MARK: - Helpers (gap-prefixed, private to this file)

/// A random source that returns a fixed list of draws, cycling.
private struct GapDraws: RandomSource {
    var values: [Double]
    var index = 0
    mutating func nextUnit() -> Double {
        defer { index += 1 }
        return values[index % values.count]
    }
}

/// A read that fails with something other than `TraceReport.InputError`.
private struct GapReadFailure: Error {}

/// The Mac app in one object: control link, data paths and wake timer, logging every adapter call
/// and every trace in one list (a trace as "trace N", N its index in `traces`), so tests can see
/// what ran in which order. `onSend` runs inside `sendControl`, after the message is accepted.
private final class GapApp: ControlLinkAdapter, DataPathAdapter, WakeScheduler {
    weak var driver: SessionDriver<FixedRandom>?
    var log: [String] = []
    var sent: [ControlMessage] = []
    var traces: [TraceEvent] = []
    var pending: [(TimeInterval, () -> Void)] = []
    var onSend: (ControlMessage) -> Void = { _ in }

    func connectControl(to peer: PeerID) { log.append("connect") }
    func authenticate(_ peer: PeerID) { log.append("authenticate") }
    func disconnectControl() { log.append("disconnect") }
    func sendControl(_ bytes: Data) -> Bool {
        let message = try! ControlCodec.decode(bytes)
        log.append("send " + String(String(describing: message).prefix { $0 != "(" }))
        sent.append(message)
        onSend(message)
        return true
    }
    func openData(_ kind: TransportKind) { log.append("open \(kind.rawValue)") }
    func closeData(_ kind: TransportKind) { log.append("close \(kind.rawValue)") }
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) { pending.append((time, fire)) }

    func trace(_ event: TraceEvent) {
        log.append("trace \(traces.count)")
        traces.append(event)
    }

    /// Fires every wake due by `time`, earliest first, setting the clock to each.
    func run(until time: TimeInterval, setClock: (TimeInterval) -> Void) {
        while let index = pending.indices.filter({ pending[$0].0 <= time }).min(by: { pending[$0].0 < pending[$1].0 }) {
            let (at, fire) = pending.remove(at: index)
            setClock(at)
            fire()
        }
        setClock(time)
    }
}

final class CoverageGapTests: XCTestCase {
    private var now: TimeInterval = 0

    private func gapDriver(_ app: GapApp, mode: DataMode = .auto) -> SessionDriver<FixedRandom> {
        let driver = SessionDriver(machine: makeMachine(mode: mode), random: FixedRandom(value: 0.5), control: app, data: app,
                                   scheduler: app, clock: { [unowned self] in self.now })
        app.driver = driver
        return driver
    }

    /// Control up and authenticated, the gateway's status and advert (BLE and peer Wi-Fi), then the
    /// first proposal accepted and its path ready, all through `driver` at the current time.
    private func gapScript<R: RandomSource>(_ driver: SessionDriver<R>, _ app: GapApp) {
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(encoded(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        driver.receiveControl(encoded(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        guard case .proposeMode(let proposal)? = app.sent.last else { return XCTFail("no first proposal") }
        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
        driver.post(.dataReady(proposal.transport))
    }

    private func gapNoRepeats(_ statuses: [SessionStatus], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(zip(statuses, statuses.dropFirst()).allSatisfy { $0 != $1 }, "a status is published only when it changes",
                      file: file, line: line)
    }

    // MARK: - Backoff.swift

    /// The system source draws in `0..<1`, and a backoff using it stays inside the documented
    /// `[max(d/2, minimum), d]` for every attempt, then stops at its budget.
    func testSystemRandomSourceStaysInTheUnitIntervalAndBoundsTheBackoff() {
        var source = SystemRandomSource()
        for _ in 0..<1_000 {
            let unit = source.nextUnit()
            XCTAssertGreaterThanOrEqual(unit, 0)
            XCTAssertLessThan(unit, 1)
        }
        var backoff = RetryBackoff(minimum: 0.5, maximum: 8, maxAttempts: 6)
        var delays: [TimeInterval] = []
        while let delay = backoff.nextDelay(using: &source) { delays.append(delay) }
        XCTAssertEqual(delays.count, 6)
        XCTAssertTrue(backoff.isExhausted)
        for (attempt, delay) in delays.enumerated() {
            let ceiling = min(8, 0.5 * pow(2, Double(attempt)))
            XCTAssertGreaterThanOrEqual(delay, max(ceiling / 2, 0.5), "attempt \(attempt)")
            XCTAssertLessThanOrEqual(delay, ceiling, "attempt \(attempt)")
        }
    }

    /// Every draw is clamped into `0...1` before use: below 0 and -infinity act as 0, above 1 and
    /// +infinity as 1, and NaN as 0. Before the fix a NaN draw made a NaN delay, a wake that never
    /// comes due, so control recovery or a data retry stalled for good.
    func testBackoffClampsEveryDrawIntoItsRange() {
        func delays(_ draw: Double) -> [TimeInterval] {
            var backoff = RetryBackoff(minimum: 1, maximum: 60, maxAttempts: 8)
            var random = GapDraws(values: [draw])
            var out: [TimeInterval] = []
            while let delay = backoff.nextDelay(using: &random) { out.append(delay) }
            return out
        }
        let shortest: [TimeInterval] = [1, 1, 2, 4, 8, 16, 30, 30]
        let longest: [TimeInterval] = [1, 2, 4, 8, 16, 32, 60, 60]
        XCTAssertEqual(delays(0), shortest)
        XCTAssertEqual(delays(-3), shortest)
        XCTAssertEqual(delays(-.infinity), shortest)
        XCTAssertEqual(delays(.nan), shortest)
        XCTAssertEqual(delays(1), longest)
        XCTAssertEqual(delays(7), longest)
        XCTAssertEqual(delays(.infinity), longest)
        XCTAssertTrue(delays(.nan).allSatisfy { $0.isFinite })
    }

    /// The exponent stops growing at 30, so a huge attempt budget cannot overflow the ceiling.
    func testBackoffExponentIsCappedAtThirty() {
        var backoff = RetryBackoff(minimum: 1, maximum: .greatestFiniteMagnitude, maxAttempts: 40)
        var random = FixedRandom(value: 1)
        var delays: [TimeInterval] = []
        while let delay = backoff.nextDelay(using: &random) { delays.append(delay) }
        XCTAssertEqual(delays.count, 40)
        XCTAssertEqual(delays[29], pow(2, 29))
        XCTAssertEqual(delays[30], pow(2, 30))
        XCTAssertEqual(delays[39], pow(2, 30))
        XCTAssertNil(backoff.nextDelay(using: &random))
    }

    /// A value that is not finite counts as the upper bound, either sign, so no setting waits
    /// forever or not at all; finite values are clamped.
    func testDeadlineClampAndEarliest() {
        XCTAssertEqual(Deadline.clamped(.nan, to: 1...5), 5)
        XCTAssertEqual(Deadline.clamped(.infinity, to: 1...5), 5)
        XCTAssertEqual(Deadline.clamped(-.infinity, to: 1...5), 5)
        XCTAssertEqual(Deadline.clamped(0, to: 1...5), 1)
        XCTAssertEqual(Deadline.clamped(9, to: 1...5), 5)
        XCTAssertEqual(Deadline.clamped(3, to: 1...5), 3)

        XCTAssertNil(Deadline.earliest())
        XCTAssertNil(Deadline.earliest(nil, nil))
        XCTAssertEqual(Deadline.earliest(nil, 4, 2, nil, 3), 2)
    }

    /// A wake is requested only when the earliest deadline changes; nothing pending forgets the
    /// request, so the same deadline afterwards is requested again.
    func testWakePlanRequestsEachNewEarliestDeadlineOnce() {
        var plan = WakePlan()
        XCTAssertNil(plan.update(earliest: nil))
        XCTAssertNil(plan.requested)
        XCTAssertEqual(plan.update(earliest: 5), 5)
        XCTAssertNil(plan.update(earliest: 5), "already requested")
        XCTAssertEqual(plan.update(earliest: 3), 3)
        XCTAssertEqual(plan.update(earliest: 7), 7, "a later deadline once the earlier one is met")
        XCTAssertNil(plan.update(earliest: nil))
        XCTAssertNil(plan.requested)
        XCTAssertEqual(plan.update(earliest: 7), 7, "requested again after it was forgotten")
    }

    // MARK: - SessionDriver.swift

    /// The shorter initializer (system random source) runs the same negotiation as a fixed source:
    /// jitter only affects backoff delays, and none is drawn here.
    func testTheSystemRandomDriverRunsTheSameNegotiation() {
        let systemApp = GapApp()
        let system = SessionDriver(machine: SessionMachine(pairedPeers: [phone], localTransports: everything),
                                   control: systemApp, data: systemApp, scheduler: systemApp,
                                   clock: { [unowned self] in self.now })
        var systemStatuses: [SessionStatus] = []
        system.onStatus = { systemStatuses.append($0) }
        let fixedApp = GapApp()
        let fixed = gapDriver(fixedApp)
        var fixedStatuses: [SessionStatus] = []
        fixed.onStatus = { fixedStatuses.append($0) }

        gapScript(system, systemApp)
        gapScript(fixed, fixedApp)
        XCTAssertEqual(system.status, .online(.peerWiFi))
        XCTAssertEqual(systemApp.log, fixedApp.log)
        XCTAssertEqual(systemApp.sent, fixedApp.sent)
        XCTAssertEqual(systemApp.pending.map { $0.0 }, fixedApp.pending.map { $0.0 })
        XCTAssertEqual(systemStatuses, fixedStatuses)
        XCTAssertEqual(Array(systemApp.log.prefix(2)), ["connect", "authenticate"])
        XCTAssertTrue(systemApp.log.contains("open peerWiFi"))
        gapNoRepeats(systemStatuses)
    }

    /// R7: a sample observed from inside an effect is queued: the call returns the previous
    /// recommendation, and the sample is handled once the pass is done, against the state the pass
    /// left. Here the pass is the switch to Auto on BLE; the queued backlog sample then promotes,
    /// so the proposal goes out after the settings, never inside them.
    func testASampleObservedWhileBusyIsQueuedThenForwarded() throws {
        let app = GapApp()
        let driver = gapDriver(app, mode: .bluetoothOnly)
        gapScript(driver, app)
        XCTAssertEqual(driver.status, .online(.bluetooth))
        XCTAssertEqual(driver.lastRecommendation, .stay)

        now = 2
        var inner: PolicyRecommendation?
        var modeWhenObserved: DataMode?
        app.onSend = { [unowned app] message in
            guard case .settings = message, inner == nil, let driver = app.driver else { return }
            modeWhenObserved = driver.machine.mode
            inner = driver.observe(DemandSample(time: 2, offeredBytesPerSecond: 20_000, queuedBytes: 70_000))
        }
        let sentBefore = app.sent.count
        driver.post(.userSelectMode(.auto))

        XCTAssertEqual(modeWhenObserved, .auto)
        XCTAssertEqual(inner, .stay, "queued: the previous recommendation comes back")
        XCTAssertEqual(driver.lastRecommendation, .promote(.queueBacklog), "then the sample was handled")
        let after = Array(app.sent.dropFirst(sentBefore))
        XCTAssertEqual(after.count, 2)
        guard case .settings(let settings)? = after.first else { return XCTFail("settings first: \(after)") }
        XCTAssertEqual(settings.mode, .auto)
        guard case .proposeMode(let proposal)? = after.last else { return XCTFail("then the promotion: \(after)") }
        XCTAssertEqual(proposal.transport, .peerWiFi)
        XCTAssertEqual(driver.status, .online(.bluetooth), "BLE carries data until peer Wi-Fi is ready")
    }

    /// The Mac's sampler calls driver.record: after a long scheduling gap, the first
    /// quiet sample is not proof that the unobserved minute was quiet.
    func testStalledSamplerDoesNotSendAnImmediateIdleDemotion() {
        let app = GapApp()
        let driver = gapDriver(app)
        gapScript(driver, app)
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        let initialProposals = app.sent.filter { if case .proposeMode = $0 { return true }; return false }.count
        func read(_ t: Int) {
            now = Double(t)
            _ = driver.record(DemandReading(time: now, bytesFromApps: 0, bytesForApps: 0))
        }
        [1, 2, 3, 100].forEach(read)
        for t in 101...160 { read(t) }
        let proposalsBeforeFreshMinute = app.sent.filter { if case .proposeMode = $0 { return true }; return false }.count
        XCTAssertEqual(proposalsBeforeFreshMinute, initialProposals)
        read(161)
        XCTAssertEqual(driver.machine.pendingProposal?.transport, .bluetooth)
        XCTAssertEqual(driver.status, .online(.peerWiFi), "a proposal alone does not switch links")
    }

    /// `resetDemand` forgets the baseline: the next reading starts a new one, and the reading after
    /// it measures from there, not from before the reset.
    func testResetDemandStartsANewBaseline() throws {
        let app = GapApp(), other = GapApp()
        let driver = gapDriver(app), unreset = gapDriver(other)
        connectDriver(driver)
        connectDriver(unreset)
        func read(_ target: SessionDriver<FixedRandom>, _ time: TimeInterval, _ bytes: UInt64) -> DemandMeasurement? {
            now = time
            return target.record(DemandReading(time: time, bytesFromApps: bytes, bytesForApps: 0))
        }
        for target in [driver, unreset] {
            XCTAssertNil(read(target, 1, 0), "the first reading is the baseline")
            XCTAssertNotNil(read(target, 2, 1_000))
        }
        driver.resetDemand()
        XCTAssertNil(read(driver, 3, 2_000), "a new baseline after the reset")
        XCTAssertNotNil(read(unreset, 3, 2_000), "without a reset the reading is measured")
        let measured = try XCTUnwrap(read(driver, 4, 2_500))
        XCTAssertEqual(measured.uplinkBytesPerSecond, 500, accuracy: 1e-9, "from the new baseline only")
        XCTAssertEqual(measured.window, 1, accuracy: 1e-9)
    }

    /// D1.6: a control connect or authentication that misses its deadline is traced once per
    /// timeout, and before its effects run, so the Mac can still see the link it gives up on.
    func testControlTimeoutsAreTracedOncePerTimeoutBeforeTheDisconnect() throws {
        let app = GapApp()
        let driver = gapDriver(app)
        var statuses: [SessionStatus] = []
        driver.onStatus = { statuses.append($0) }
        driver.onTrace = { [unowned app] in app.trace($0) }
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))   // the peer never authenticates
        app.run(until: 900) { self.now = $0 }

        let authentication = app.traces.filter { $0 == .controlTimeout(.authentication) }.count
        let connect = app.traces.filter { $0 == .controlTimeout(.connect) }.count
        XCTAssertEqual(authentication, driver.machine.authenticationTimeouts)
        XCTAssertEqual(connect, driver.machine.connectTimeouts)
        XCTAssertEqual(authentication, 1, "the only connected link")
        XCTAssertGreaterThanOrEqual(connect, 1, "reconnection attempts find no gateway")

        for kind in [ControlTimeout.authentication, .connect] {
            let index = try XCTUnwrap(app.traces.firstIndex(of: .controlTimeout(kind)))
            let position = try XCTUnwrap(app.log.firstIndex(of: "trace \(index)"))
            let next = app.log[(position + 1)...].first { !$0.hasPrefix("trace ") }
            XCTAssertEqual(next, "disconnect", "\(kind) is traced before the disconnect it causes")
        }
        XCTAssertFalse(app.traces.contains(.controlTimeout(.proposalAnswer)))
        gapNoRepeats(statuses)
    }

    /// D1.5: a path that misses its setup deadline is closed, then traced as failed, once per
    /// timeout. A decision answering no proposal in flight is not traced and opens nothing.
    func testAMissedSetupDeadlineClosesThePathThenTracesIt() throws {
        let app = GapApp()
        let driver = gapDriver(app)
        var statuses: [SessionStatus] = []
        driver.onStatus = { statuses.append($0) }
        driver.onTrace = { [unowned app] in app.trace($0) }
        connectDriver(driver)
        driver.receiveControl(encoded(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        driver.receiveControl(encoded(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        guard case .proposeMode(let proposal)? = app.sent.last else { return XCTFail("no first proposal") }
        XCTAssertEqual(proposal.transport, .peerWiFi)

        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id &+ 99, accepted: true))))
        XCTAssertFalse(app.traces.contains { if case .decision = $0 { return true } else { return false } }, "stale: no trace")
        XCTAssertFalse(app.log.contains("open peerWiFi"), "stale: nothing opens")
        XCTAssertTrue(driver.machine.controlUp, "and the link is kept")

        now = 1
        driver.receiveControl(encoded(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
        XCTAssertEqual(app.traces.last, .decision(accepted: true))
        XCTAssertTrue(app.log.contains("open peerWiFi"))

        // The path never becomes ready.
        app.run(until: 60) { self.now = $0 }
        let failures = app.traces.filter { if case .dataLinkFailed = $0 { return true } else { return false } }
        XCTAssertGreaterThanOrEqual(driver.machine.dataSetupTimeouts, 1)
        XCTAssertEqual(failures.count, driver.machine.dataSetupTimeouts)
        XCTAssertEqual(failures.first, .dataLinkFailed(.peerWiFi))
        let index = try XCTUnwrap(app.traces.firstIndex(of: .dataLinkFailed(.peerWiFi)))
        let traced = try XCTUnwrap(app.log.firstIndex(of: "trace \(index)"))
        let closed = try XCTUnwrap(app.log.firstIndex(of: "close peerWiFi"))
        XCTAssertLessThan(closed, traced, "closed first, then traced (D1.5)")
        XCTAssertNotEqual(driver.status, .online(.peerWiFi))
        gapNoRepeats(statuses)

        // A tick with nothing due publishes nothing.
        let published = statuses.count
        driver.post(.tick)
        XCTAssertEqual(statuses.count, published)
    }

    // MARK: - RouteJournal.swift (public API)

    private static let gapLow = JournalTarget.route(family: .ipv4, destination: "0.0.0.0/1")
    private static let gapUtun = JournalValue.route(JournalRoute(interface: "utun7"))

    func testJournalTargetsDescribeThemselves() {
        XCTAssertEqual(JournalTarget.route(family: .ipv4, destination: "0.0.0.0/1").description, "route ipv4 0.0.0.0/1")
        XCTAssertEqual(JournalTarget.route(family: .ipv6, destination: "default").description, "route ipv6 default")
        XCTAssertEqual(JournalTarget.dnsResolvers(service: "svc-1").description, "dns svc-1")
        XCTAssertEqual(JournalTarget.proxy(service: "svc-1", kind: .socks).description, "proxy socks svc-1")
        XCTAssertEqual(JournalTarget.proxy(service: "svc-1", kind: .secureWeb).description, "proxy secureWeb svc-1")
        XCTAssertEqual("\(JournalTarget.proxy(service: "svc-1", kind: .web))", "proxy web svc-1")
    }

    /// Fail-closed holds only after a failure or a crash, follows `setPolicy` both ways, and is
    /// kept across encode and decode.
    func testSetPolicySwitchesFailClosedAndPersists() throws {
        var journal = RouteJournal()
        try journal.record(Self.gapLow, prior: nil, applied: Self.gapUtun)
        let observed = ObservedNetworkState(values: [Self.gapLow: Self.gapUtun])
        let restore = RestoreStep(target: Self.gapLow, expectedCurrent: Self.gapUtun, restoreTo: nil)
        XCTAssertEqual(journal.plan(for: .unexpectedFailure, observed: observed).steps, [restore])

        journal.setPolicy(.failClosed)
        XCTAssertEqual(journal.policy, .failClosed)
        for reason in [DisconnectReason.unexpectedFailure, .crashRecovery] {
            let plan = journal.plan(for: reason, observed: observed)
            XCTAssertEqual(plan.disposition, .holdFailClosed, "\(reason)")
            XCTAssertEqual(plan.held, [Self.gapLow])
            XCTAssertTrue(plan.steps.isEmpty)
            XCTAssertFalse(plan.isSettled)
        }
        let intentional = journal.plan(for: .intentional, observed: observed)
        XCTAssertEqual(intentional.disposition, .restore)
        XCTAssertEqual(intentional.steps, [restore])

        let reloaded = try RouteJournal.decode(journal.encode())
        XCTAssertEqual(reloaded, journal)
        XCTAssertEqual(reloaded.policy, .failClosed)

        journal.setPolicy(.restoreOrdinaryNetworking)
        XCTAssertEqual(journal.plan(for: .crashRecovery, observed: observed).disposition, .restore)
    }

    /// Every field that could reach a command line is checked when recorded: prefixes, addresses,
    /// zones, interface and service names, resolver counts, proxy hosts and ports, and the value's
    /// case against the target's. Each refused change leaves the journal empty.
    func testRecordRefusesEachMalformedField() throws {
        let dns = JournalTarget.dnsResolvers(service: "svc")
        let socks = JournalTarget.proxy(service: "svc", kind: .socks)
        func proxy(_ host: String, _ port: Int, enabled: Bool = true) -> JournalValue {
            .proxy(JournalProxy(enabled: enabled, host: host, port: port))
        }
        let label63 = String(repeating: "a", count: 63)
        let cases: [(JournalTarget, JournalValue, RouteJournalError, String)] = [
            (.route(family: .ipv4, destination: "10.0.0.0/"), Self.gapUtun, .invalidTarget(1), "empty prefix length"),
            (.route(family: .ipv4, destination: "10.0.0.0/0032"), Self.gapUtun, .invalidTarget(1), "four-digit length"),
            (.route(family: .ipv4, destination: "10.0.0.0/3a"), Self.gapUtun, .invalidTarget(1), "non-digit length"),
            (.route(family: .ipv4, destination: "256.0.0.0/8"), Self.gapUtun, .invalidTarget(1), "octet over 255"),
            (.route(family: .ipv4, destination: "1.2.3/8"), Self.gapUtun, .invalidTarget(1), "three octets"),
            (.route(family: .ipv4, destination: "10.0.0.0%en0"), Self.gapUtun, .invalidTarget(1), "zone in a destination"),
            (.route(family: .ipv6, destination: "::/129"), Self.gapUtun, .invalidTarget(1), "IPv6 length over 128"),
            (.route(family: .ipv6, destination: "1::2::3"), Self.gapUtun, .invalidTarget(1), "two ::"),
            (.route(family: .ipv6, destination: "1:2:3:4:5:6:7:8:9"), Self.gapUtun, .invalidTarget(1), "nine groups"),
            (.route(family: .ipv6, destination: "12345::/1"), Self.gapUtun, .invalidTarget(1), "five-digit group"),
            (.dnsResolvers(service: ""), .resolvers(["192.0.2.53"]), .invalidTarget(1), "empty service"),
            (.dnsResolvers(service: String(repeating: "s", count: 129)), .resolvers(["192.0.2.53"]), .invalidTarget(1), "long service"),
            (.proxy(service: "svc id", kind: .web), proxy("localhost", 8080), .invalidTarget(1), "space in service"),
            (Self.gapLow, .route(JournalRoute()), .invalidValue(1), "route with neither gateway nor interface"),
            (Self.gapLow, .route(JournalRoute(gateway: "2001:db8::1")), .invalidValue(1), "IPv6 gateway on an IPv4 route"),
            (Self.gapLow, .route(JournalRoute(gateway: "192.0.2.1%en0")), .invalidValue(1), "zone on IPv4"),
            (.route(family: .ipv6, destination: "default"), .route(JournalRoute(gateway: "fe80::1%")), .invalidValue(1), "empty zone"),
            (Self.gapLow, .route(JournalRoute(interface: "1en")), .invalidValue(1), "interface starting with a digit"),
            (Self.gapLow, .route(JournalRoute(interface: "abcdefghijklmnop")), .invalidValue(1), "16-character interface"),
            (Self.gapLow, .route(JournalRoute(interface: "en-0")), .invalidValue(1), "hyphen in interface"),
            (dns, .resolvers(Array(repeating: "192.0.2.53", count: 17)), .invalidValue(1), "17 resolvers"),
            (dns, .resolvers(["192.0.2.53%en0"]), .invalidValue(1), "zone on an IPv4 resolver"),
            (socks, proxy("localhost", 65_536), .invalidValue(1), "port over 65535"),
            (socks, proxy("localhost", -1), .invalidValue(1), "negative port"),
            (socks, proxy("localhost", 0), .invalidValue(1), "enabled on port 0"),
            (socks, proxy("-bad.example", 1080), .invalidValue(1), "label starting with a hyphen"),
            (socks, proxy("bad-.example", 1080), .invalidValue(1), "label ending with a hyphen"),
            (socks, proxy("a..example", 1080), .invalidValue(1), "empty label"),
            (socks, proxy("under_score.example", 1080), .invalidValue(1), "underscore in a host"),
            (socks, proxy(label63 + "a.example", 1080), .invalidValue(1), "64-character label"),
            (socks, proxy([label63, label63, label63, String(repeating: "a", count: 62)].joined(separator: "."), 1080),
             .invalidValue(1), "254-character host"),
            (dns, proxy("localhost", 1080), .valueMismatch(1), "proxy value for DNS"),
            (socks, .resolvers(["192.0.2.53"]), .valueMismatch(1), "resolvers for a proxy"),
            (Self.gapLow, .resolvers(["192.0.2.53"]), .valueMismatch(1), "resolvers for a route"),
        ]
        for (target, value, error, note) in cases {
            var journal = RouteJournal()
            XCTAssertThrowsError(try journal.record(target, prior: nil, applied: value), note) {
                XCTAssertEqual($0 as? RouteJournalError, error, note)
            }
            XCTAssertTrue(journal.isEmpty, note)
        }

        // A mismatched prior is refused just as a mismatched applied value is.
        var journal = RouteJournal()
        XCTAssertThrowsError(try journal.record(dns, prior: Self.gapUtun, applied: .resolvers(["192.0.2.53"]))) {
            XCTAssertEqual($0 as? RouteJournalError, .valueMismatch(1))
        }

        // The edges that are allowed.
        try journal.record(.route(family: .ipv4, destination: "10.0.0.0/32"), prior: nil, applied: Self.gapUtun)
        try journal.record(.route(family: .ipv6, destination: "::/128"), prior: nil, applied: Self.gapUtun)
        try journal.record(.route(family: .ipv6, destination: "1:2:3:4:5:6:7::"), prior: nil, applied: Self.gapUtun)
        try journal.record(.route(family: .ipv6, destination: "::ffff:192.0.2.1/128"), prior: nil, applied: Self.gapUtun)
        try journal.record(.dnsResolvers(service: String(repeating: "s", count: 128)), prior: nil,
                           applied: .resolvers(Array(repeating: "fe80::53%en0", count: 16)))
        try journal.record(Self.gapLow, prior: nil, applied: .route(JournalRoute(interface: "abcdefghijklmno")))
        try journal.record(socks, prior: nil, applied: proxy("", 0, enabled: false))
        try journal.record(socks, prior: nil, applied: proxy("2001:db8::1", 65_535))
        try journal.record(socks, prior: nil,
                           applied: proxy([label63, label63, label63, String(repeating: "a", count: 61)].joined(separator: "."), 1))
        XCTAssertEqual(journal.entries.map(\.sequence), [1, 2, 3, 4, 5, 6, 7, 8, 9])
    }

    // MARK: - TraceReport.swift (public API)

    private let gapClientTrace = traceLines([
        (0, "status", "connectingControl"),
        (1, "status", "online(peerWiFi)"),
        (5, "queue", "0 bytes, oldest 0.0 s"),
    ])

    /// A variant that changes more than one variable is flagged; a trial without an iPhone trace
    /// says so in the offset and line rows.
    func testMarkdownFlagsAMixedVariantAndAMissingGatewayTrace() {
        let mixed = RecoveryExperiment.Strategy(heartbeat: .every15s, recreateListenerOnConfirmedFailure: true)
        let trial = TraceReport.analyzeTrial(clientJSONLines: gapClientTrace, gatewayJSONLines: nil,
                                             variant: mixed, lifecycle: .foreground)
        XCTAssertEqual(trial.offsetSource, .noGateway)
        XCTAssertNil(trial.offset)
        XCTAssertNil(trial.gateway)
        XCTAssertNil(trial.gatewayFlow)
        let markdown = TraceReport.markdown(trial)
        XCTAssertTrue(markdown.contains("| Variant | `hb15+listener` |"))
        XCTAssertTrue(markdown.contains("| Variant check | changes more than one variable; not a valid W2 variant |"))
        XCTAssertTrue(markdown.contains("| Gateway offset | none: no iPhone trace |"))
        XCTAssertTrue(markdown.contains("| iPhone (gateway) | not supplied | | | |"))

        let single = TraceReport.analyzeTrial(clientJSONLines: gapClientTrace, gatewayJSONLines: nil, variant: .control)
        XCTAssertFalse(TraceReport.markdown(single).contains("Variant check"))
    }

    /// The path table shows 50 rows per side and counts the rest.
    func testPathTableShowsFiftyRowsAndCountsTheRest() {
        var items: [(Double, String, String)] = [(0, "status", "connectingControl")]
        for second in 0..<55 { items.append((1 + Double(second), "pathAccepted", "peerToPeer for peerWiFi")) }
        items.append((60, "status", "online(peerWiFi)"))
        let trial = TraceReport.analyzeTrial(clientJSONLines: traceLines(items), gatewayJSONLines: nil)
        XCTAssertEqual(trial.client.rejected, 0)
        XCTAssertEqual(trial.clientFlow.paths.count, 55)
        let lines = TraceReport.markdown(trial).split(separator: "\n").map(String.init)
        let rows = lines.filter { $0.hasPrefix("| Mac | ") && $0.hasSuffix(" | accepted | `peerToPeer for peerWiFi` |") }
        XCTAssertEqual(rows.count, 50)
        XCTAssertEqual(rows.first, "| Mac | 1.000 | accepted | `peerToPeer for peerWiFi` |")
        XCTAssertTrue(lines.contains("| Mac | 5 more not shown | | |"))
    }

    func testFixedPointEdges() {
        XCTAssertEqual(TraceReport.fixed(4.5, decimals: 0), "5")
        XCTAssertEqual(TraceReport.fixed(-2.5, decimals: 0), "-3")
        XCTAssertEqual(TraceReport.fixed(-0.4, decimals: 0), "0")
        XCTAssertEqual(TraceReport.fixed(0.25, decimals: 1), "0.3")
        XCTAssertEqual(TraceReport.fixed(-0.25, decimals: 1), "-0.3")
        XCTAssertEqual(TraceReport.fixed(2, decimals: 1), "2.0")
        XCTAssertEqual(TraceReport.fixed(123.456789, decimals: 6), "123.456789")
        XCTAssertEqual(TraceReport.fixed(1, decimals: 7), "n/a")
        XCTAssertEqual(TraceReport.fixed(1, decimals: -1), "n/a")
        XCTAssertEqual(TraceReport.fixed(1e12), "n/a")
        XCTAssertEqual(TraceReport.fixed(-1e12), "n/a")
        XCTAssertEqual(TraceReport.fixed(-.infinity), "n/a")
        XCTAssertEqual(TraceReport.fixed(999_999_999_999.4, decimals: 0), "999999999999")
    }

    func testLabelsTokensAndReliability() {
        typealias Source = TraceReport.OffsetSource
        let all: [Source] = [.supplied, .unaligned, .noGateway] + TransportKind.allCases.map(Source.estimated)
        for source in all { XCTAssertEqual(Source(token: source.token), source, source.token) }
        XCTAssertEqual(Set(all.map(\.token)).count, all.count)
        XCTAssertEqual(Source.noGateway.token, "none")
        XCTAssertEqual(Source.estimated(.usb).token, "estimated(usb)")
        for token in ["", "estimated(bogus)", "Supplied", "none ", "estimated()"] { XCTAssertNil(Source(token: token), token) }

        for variant in TraceReport.knownVariants { XCTAssertEqual(TraceReport.variant(named: variant.token), variant) }
        XCTAssertNil(TraceReport.variant(named: "hb15+listener"), "a mixed variant is not a W2 variant")
        XCTAssertNil(TraceReport.variant(named: ""))
        XCTAssertEqual(TraceReport.variantLabel(nil), "unspecified")
        XCTAssertEqual(TraceReport.lifecycleLabel(nil), "unspecified")
        XCTAssertEqual(TraceReport.lifecycleLabel(.lockBursts), "lockBursts")

        typealias Counts = TraceReport.LineCounts
        XCTAssertFalse(Counts(lines: 0, rejected: 0, malformed: 0, outOfOrder: 0).isUnreliable)
        XCTAssertFalse(Counts(lines: 100, rejected: 1, malformed: 0, outOfOrder: 50).isUnreliable, "exactly 1 % is reliable")
        XCTAssertTrue(Counts(lines: 100, rejected: 1, malformed: 1, outOfOrder: 0).isUnreliable)
        XCTAssertTrue(Counts(lines: 199, rejected: 1, malformed: 1, outOfOrder: 0).isUnreliable)
        XCTAssertFalse(Counts(lines: 200, rejected: 1, malformed: 1, outOfOrder: 0).isUnreliable)

        let clean = Counts(lines: 100, rejected: 0, malformed: 0, outOfOrder: 0)
        let refusing = Counts(lines: 100, rejected: 2, malformed: 0, outOfOrder: 0)
        func record(client: Counts, gateway: Counts?) -> TraceReport.TrialRecord {
            TraceReport.TrialRecord(variant: .control, lifecycle: .lockIdle, offsetSource: .supplied, observed: 1, online: 1,
                                    client: client, gateway: gateway, outages: [])
        }
        XCTAssertFalse(record(client: clean, gateway: clean).isUnreliable)
        XCTAssertFalse(record(client: clean, gateway: nil).isUnreliable)
        XCTAssertTrue(record(client: clean, gateway: refusing).isUnreliable, "either side")
        XCTAssertTrue(record(client: refusing, gateway: nil).isUnreliable)
    }

    // MARK: TraceReport: reading a CSV back

    /// A trial CSV built by hand: header, one trial row and one recovered outage.
    private func gapCSVRows() -> [[String]] {
        let trial = ["trial", "control", "lockIdle", "0.000", "supplied", "10.000", "8.000", "1", "1", "0",
                     "5", "0", "0", "0", "3", "0", "0", "0"] + Array(repeating: "", count: 12)
        let outage = ["outage", "control", "lockIdle"] + Array(repeating: "", count: 15)
            + ["1", "2.000", "4.000", "2.000", "recovered", "control", "client", "status", "offline(controlLost)", "2.000",
               "locked", "0.500"]
        return [TraceReport.csvHeader, trial, outage]
    }

    private func gapCSV(_ rows: [[String]]) -> String { rows.map { $0.joined(separator: ",") }.joined(separator: "\n") + "\n" }

    /// `rows` with field `column` of row `row` (0 is the header) set to `value`.
    private func gapEdit(_ row: Int, _ column: Int, _ value: String) -> String {
        var rows = gapCSVRows()
        rows[row][column] = value
        return gapCSV(rows)
    }

    func testAHandWrittenCSVReadsBackAndQuotedFieldsAreTheSame() throws {
        let expected = TraceReport.TrialRecord(
            variant: .control, lifecycle: .lockIdle, offsetSource: .supplied, observed: 10, online: 8,
            client: TraceReport.LineCounts(lines: 5, rejected: 0, malformed: 0, outOfOrder: 0),
            gateway: TraceReport.LineCounts(lines: 3, rejected: 0, malformed: 0, outOfOrder: 0),
            outages: [TraceReport.OutageRecord(duration: 2, endReason: .recovered, firstFailure: .control, timeToFirstData: 0.5)])
        XCTAssertEqual(try TraceReport.parseCSV(gapCSV(gapCSVRows())), expected)

        // RFC 4180 quoting, empty fields included, reads as the same fields.
        let quoted = gapCSVRows().map { row in row.map { "\"\($0)\"" } }
        XCTAssertEqual(try TraceReport.parseCSV(gapCSV(quoted)), expected)
        // Blank lines are skipped but still counted for line numbers.
        var spaced = gapCSVRows().map { $0.joined(separator: ",") }
        spaced.insert("   ", at: 1)
        XCTAssertEqual(try TraceReport.parseCSV(spaced.joined(separator: "\n")), expected)
    }

    func testEachCSVFaultNamesItsLine() {
        var extraTrial = gapCSVRows()
        extraTrial.insert(extraTrial[1], at: 2)
        var short = gapCSVRows()
        short[1].removeLast()
        var noGatewayCounts = gapCSVRows()
        for column in 14...17 { noGatewayCounts[1][column] = "" }
        let cases: [(String, Int, String)] = [
            (gapCSV(short), 2, "expected 30 fields"),
            (gapCSV(extraTrial), 3, "more than one trial row"),
            (gapEdit(1, 20, "1"), 2, "field filled that this row type leaves empty"),
            (gapEdit(1, 4, "guessed"), 2, "unknown offset source"),
            (gapEdit(1, 3, ""), 2, "offset does not match its source"),
            (gapEdit(1, 4, "none"), 2, "offset does not match its source"),
            (gapCSV(noGatewayCounts), 2, "gateway counts missing"),
            (gapEdit(1, 6, "11.000"), 2, "online or observed time out of range"),
            (gapEdit(1, 5, "-1.000"), 2, "online or observed time out of range"),
            (gapEdit(1, 5, "1e3"), 2, "expected a decimal number in column observed_s"),
            (gapEdit(1, 7, "+1"), 2, "expected a whole number in column outages"),
            (gapEdit(2, 1, "hb15"), 3, "labels differ from the trial row"),
            (gapEdit(2, 5, "x"), 3, "field filled that this row type leaves empty"),
            (gapEdit(2, 18, "2"), 3, "outage index out of sequence"),
            (gapEdit(2, 21, "3.000"), 3, "duration does not match start and end"),
            (gapEdit(2, 22, "vanished"), 3, "unknown end reason"),
            (gapEdit(2, 23, "radio"), 3, "unknown failure layer"),
            (gapEdit(2, 24, "elsewhere"), 3, "failure event fields are inconsistent or hold unexpected text"),
            (gapEdit(2, 23, "unknown"), 3, "failure event fields are inconsistent or hold unexpected text"),
            (gapEdit(2, 25, "bad kind"), 3, "failure event fields are inconsistent or hold unexpected text"),
            (gapEdit(2, 22, "observationEnded"), 3, "first data on an outage that did not recover"),
            (gapEdit(2, 0, "summary"), 3, "unknown record type"),
            (gapEdit(1, 1, "\"con\"\"trol\""), 2, "unknown variant"),
            (gapEdit(1, 1, "\"control\"x"), 2, "broken quoting"),
            (gapEdit(1, 1, "con\"trol"), 2, "broken quoting"),
            (gapEdit(2, 29, "\"0.500"), 3, "broken quoting"),
        ]
        for (text, line, problem) in cases {
            XCTAssertThrowsError(try TraceReport.parseCSV(text), problem) { error in
                XCTAssertEqual(error as? TraceReport.CSVError, TraceReport.CSVError(line: line, problem: problem))
            }
        }
    }

    // MARK: TraceReport: pooling and the command line

    /// Groups sort by lifecycle, then the protocol's variant order, with mixed and unspecified
    /// labels after the known ones (by label) and an unspecified lifecycle last.
    func testPoolOrdersMixedAndUnspecifiedLabelsLast() {
        let counts = TraceReport.LineCounts(lines: 10, rejected: 0, malformed: 0, outOfOrder: 0)
        func record(_ variant: RecoveryExperiment.Strategy?, _ lifecycle: RecoveryExperiment.Lifecycle?) -> TraceReport.TrialRecord {
            TraceReport.TrialRecord(variant: variant, lifecycle: lifecycle, offsetSource: .supplied, observed: 10, online: 10,
                                    client: counts, gateway: counts, outages: [])
        }
        let mixed = RecoveryExperiment.Strategy(heartbeat: .every5s, warmAuthenticatedSession: true)
        let pooled = TraceReport.pool([
            record(.control, nil), record(nil, .lockIdle), record(mixed, .lockIdle), record(TraceReport.variant(named: "hb15"), .lockIdle),
            record(.control, .lockIdle), record(RecoveryExperiment.Strategy(warmAuthenticatedSession: true), .foreground),
        ])
        XCTAssertEqual(pooled.map { "\(TraceReport.lifecycleLabel($0.lifecycle))/\(TraceReport.variantLabel($0.variant))" },
                       ["foreground/warmSession", "lockIdle/control", "lockIdle/hb15", "lockIdle/hb5+warmSession",
                        "lockIdle/unspecified", "unspecified/control"])
        XCTAssertTrue(pooled.allSatisfy { $0.trials == 1 && $0.outages == 0 })
    }

    /// The summary's notes for unlabeled, unaligned and unreliable trials and for refused or
    /// malformed lines, in the singular and the plural.
    func testSummaryNotesForUnlabeledAndUnreliableTrials() {
        let refusing = TraceReport.LineCounts(lines: 100, rejected: 1, malformed: 1, outOfOrder: 0)
        let unlabeled = TraceReport.TrialRecord(
            variant: nil, lifecycle: .lockIdle, offsetSource: .noGateway, observed: 60, online: 30, client: refusing, gateway: nil,
            outages: [TraceReport.OutageRecord(duration: 2, endReason: .recovered, firstFailure: .control, timeToFirstData: nil)])
        XCTAssertTrue(unlabeled.isUnreliable)

        let one = TraceReport.summaryMarkdown(TraceReport.pool([unlabeled]))
        for line in [
            "# Trace summary · 1 trial",
            "- 1 trial has an unspecified variant or lifecycle and cannot be matched to a control.",
            "- 1 trial has more than 1 % of lines malformed or refused; treat it as unreliable.",
            "- Trace lines across these trials: 1 refused, 1 malformed.",
        ] {
            XCTAssertTrue(one.contains(line), line)
        }
        XCTAssertTrue(one.contains("- 1 trial was analyzed without the iPhone trace"))
        XCTAssertFalse(one.contains("no control trial"), "an unlabeled variant is not compared")

        let two = TraceReport.summaryMarkdown(TraceReport.pool([unlabeled, unlabeled]))
        for line in [
            "# Trace summary · 2 trials",
            "- 2 trials have an unspecified variant or lifecycle and cannot be matched to a control.",
            "- 2 trials have more than 1 % of lines malformed or refused; treat them as unreliable.",
            "- Trace lines across these trials: 2 refused, 2 malformed.",
        ] {
            XCTAssertTrue(two.contains(line), line)
        }
        XCTAssertTrue(two.contains("- 2 trials were analyzed without the iPhone trace"))
    }

    func testCommandLineEdges() {
        var reads: [String] = []
        let option = TraceReport.run(arguments: ["summarize", "a.csv", "--format", "csv"]) { reads.append($0); return "" }
        XCTAssertEqual(option.exitCode, TraceReport.ExitCode.usage)
        XCTAssertTrue(option.standardError.hasPrefix("topspot-trace: unknown option --format\n"))
        XCTAssertEqual(option.standardOutput, "")
        XCTAssertEqual(reads, [], "a usage error reads nothing")

        let failing = TraceReport.run(arguments: ["summarize", "a.csv"]) { _ in throw GapReadFailure() }
        XCTAssertEqual(failing, TraceReport.CommandResult(exitCode: TraceReport.ExitCode.noInput, standardOutput: "",
                                                          standardError: "topspot-trace: cannot read a.csv: read failed\n"))

        let emptyValue = TraceReport.run(arguments: ["analyze", "--mac=", "--phone", "p.jsonl"]) { reads.append($0); return "" }
        XCTAssertEqual(emptyValue.exitCode, TraceReport.ExitCode.usage)
        XCTAssertTrue(emptyValue.standardError.contains("--mac needs a value"))
        XCTAssertEqual(reads, [])

        for flag in ["--help", "-h"] {
            let help = TraceReport.run(arguments: [flag]) { _ in "" }
            XCTAssertEqual(help, TraceReport.CommandResult(exitCode: 0, standardOutput: TraceReport.usage, standardError: ""))
        }
    }
}
