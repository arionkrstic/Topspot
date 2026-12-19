import Foundation
import XCTest
import TopspotCore

// MARK: - Simulated Mac and iPhone pair

struct RigLoad {
    var rate: Double
    var queued: Int
    init(_ rate: Double, queued: Int = 0) {
        self.rate = rate
        self.queued = queued
    }
}

struct RigProposal: Equatable {
    let time: TimeInterval
    let transport: TransportKind
}

struct RigTransition: Equatable {
    let time: TimeInterval
    let transport: TransportKind?
}

struct RigEffect: Equatable {
    let time: TimeInterval
    let effect: SessionEffect
}

struct RigGatewayEffect: Equatable {
    let time: TimeInterval
    let effect: GatewayEffect
}

/// A Mac-side `TransportCoordinator` (real `SessionMachine` and `TransportPolicy`) and an
/// iPhone-side `GatewayMachine`, joined by a simulated BLE control link and by data links
/// that come up `linkSetup` seconds after they are opened. The clock is fake and moves only
/// when the test advances it. Control messages round-trip through `ControlCodec`. The rig
/// makes no transport decisions; it only carries each side's effects to the other side.
final class CoordinatorRig {
    let mac: PeerID
    private(set) var coordinator: TransportCoordinator<FixedRandom>
    private(set) var gateway: GatewayMachine
    private(set) var now: TimeInterval = 0
    let linkSetup: TimeInterval

    /// Data links that fail instead of coming up, for example AWDL that cannot start.
    var failingLinks: Set<TransportKind> = []
    /// When false, every BLE control connection attempt fails at once.
    var controlReachable = true
    /// When true, the session-layer handshake waits for `completeAuthentication()`.
    var holdAuthentication = false
    /// When true, capability adverts from the phone stay in flight until released.
    var holdGatewayAdverts = false

    private(set) var openLinks: Set<TransportKind> = []
    private(set) var clientLog: [RigEffect] = []
    private(set) var gatewayLog: [RigGatewayEffect] = []
    private(set) var transitionLog: [RigTransition] = []

    private enum Action {
        case client(SessionEvent)
        case gateway(GatewayEvent)
        case linkReady(TransportKind, TimeInterval)
        case linkFailed(TransportKind, TimeInterval)
    }

    private struct Scheduled {
        let time: TimeInterval
        let order: Int
        let action: Action
    }

    private var queue: [Action] = []
    private var timers: [Scheduled] = []
    private var timerOrder = 0
    private var pendingLinks: [TransportKind: TimeInterval] = [:]
    private var heldAdverts: [ControlMessage] = []
    private var heldAuthentication: PeerID?
    private var lastActive: TransportKind?

    init(mode: DataMode = .auto,
         local: Set<TransportKind> = everything,
         gatewayTransports: Set<TransportKind> = everything,
         policy: PolicyConfiguration = PolicyConfiguration(),
         linkSetup: TimeInterval = 0.5) {
        let macID = PeerID("mac-A")
        let machine = SessionMachine(pairedPeers: [phone], localTransports: local, mode: mode,
                                     configuration: SessionConfiguration(), random: FixedRandom(value: 0.5))
        self.mac = macID
        self.coordinator = TransportCoordinator(machine: machine, policy: TransportPolicy(configuration: policy),
                                                random: FixedRandom(value: 0.5))
        self.gateway = GatewayMachine(pairedClients: [macID], localTransports: gatewayTransports)
        self.linkSetup = linkSetup
    }

    /// Starts in Bluetooth only, waits for BLE data, then the user picks Auto at
    /// `linkSetup + 0.5` (t = 1 by default) while BLE keeps carrying data.
    static func onBluetoothInAuto(policy: PolicyConfiguration = PolicyConfiguration(),
                                  linkSetup: TimeInterval = 0.5) -> CoordinatorRig {
        let rig = CoordinatorRig(mode: .bluetoothOnly, policy: policy, linkSetup: linkSetup)
        rig.start()
        rig.advance(to: linkSetup + 0.5)
        rig.user(.userSelectMode(.auto))
        return rig
    }

    var status: SessionStatus { coordinator.status }
    var active: TransportKind? { coordinator.machine.active }

    // MARK: Driving

    /// The phone starts its gateway with cellular; the Mac powers BLE and connects.
    func start(at time: TimeInterval = 0) {
        advance(to: time)
        run(.gateway(.userStart), .gateway(.cellularChanged(true)),
            .client(.bluetoothChanged(.poweredOn)), .client(.userConnect(phone)))
    }

    func user(_ event: SessionEvent) {
        run(.client(event))
    }

    func phoneEvent(_ event: GatewayEvent) {
        run(.gateway(event))
    }

    /// One demand sample at `time`, after every link and wake due by then. Returns the
    /// effects the sample itself produced.
    @discardableResult
    func demand(_ rate: Double, queued: Int = 0, at time: TimeInterval) -> [SessionEffect] {
        advance(to: time)
        let effects = coordinator.observe(DemandSample(time: time, offeredBytesPerSecond: rate, queuedBytes: queued))
        carryClient(effects)
        pump()
        noteTransition()
        return effects
    }

    /// One reading of the Mac's counters through the coordinator's own `DemandMeter` (D16), after
    /// every link and wake due by then. Effects, including BLE control pings, are carried to the
    /// gateway; the gateway's answers come back at once.
    @discardableResult
    func record(_ reading: DemandReading, bluetoothDataHealthy: Bool = true) -> DemandStep {
        advance(to: reading.time)
        let step = coordinator.record(reading, bluetoothDataHealthy: bluetoothDataHealthy)
        carryClient(step.effects)
        pump()
        noteTransition()
        return step
    }

    /// The iPhone samples its counters for its client; the gateway machine decides whether a
    /// demand report goes out over control.
    func gatewaySample(_ reading: GatewayDemandReading) {
        advance(to: reading.time)
        run(.gateway(.demandSampled(reading)))
    }

    /// Samples `workload` every `step` seconds from `start` through `end` inclusive.
    func replay(from start: TimeInterval, through end: TimeInterval, every step: TimeInterval = 1,
                _ workload: (TimeInterval) -> RigLoad) {
        var index = 0
        while true {
            let time = start + Double(index) * step
            guard time <= end else { break }
            let load = workload(time)
            demand(load.rate, queued: load.queued, at: time)
            index += 1
        }
    }

    /// Fires every link event and wake due by `time`, in time order, then sets the clock.
    func advance(to time: TimeInterval) {
        precondition(time >= now, "the fake clock only moves forward")
        while let index = nextTimer(notAfter: time) {
            let timer = timers.remove(at: index)
            now = max(now, timer.time)
            queue.append(timer.action)
            pump()
        }
        now = time
    }

    /// A cable is plugged in or pulled. `phoneSeesIt: false` models a cable the phone has
    /// not trusted, so the gateway does not consider it attached.
    func setCable(_ attached: Bool, phoneSeesIt: Bool = true) {
        if attached {
            if phoneSeesIt { run(.gateway(.usbAttachment(true))) }
            run(.client(.usbAttachment(true)))
        } else {
            openLinks.remove(.usb)
            pendingLinks.removeValue(forKey: .usb)
            run(.client(.usbAttachment(false)), .gateway(.usbAttachment(false)))
        }
    }

    /// A working data link drops under both ends.
    func failLink(_ kind: TransportKind) {
        openLinks.remove(kind)
        run(.client(.dataFailed(kind)), .gateway(.dataLinkClosed(kind)))
    }

    /// BLE control drops under both ends.
    func loseControl() {
        run(.client(.controlLost), .gateway(.controlLost))
    }

    /// A data link that shows up without agreement, for example a cable or AWDL link.
    func offerUnagreedLink(_ kind: TransportKind) {
        run(.client(.dataReady(kind)), .gateway(.dataLinkBound(kind)))
    }

    func completeAuthentication() {
        guard let peer = heldAuthentication else { return }
        heldAuthentication = nil
        run(.gateway(.clientAuthenticated(mac)), .client(.peerAuthenticated(peer)))
    }

    func releaseGatewayAdverts() {
        let held = heldAdverts
        heldAdverts = []
        for message in held { queue.append(.client(.received(message))) }
        pump()
    }

    // MARK: Queries

    func proposalLog(after time: TimeInterval) -> [RigProposal] {
        clientLog.compactMap { entry in
            guard entry.time > time, case .send(.proposeMode(let proposal)) = entry.effect else { return nil }
            return RigProposal(time: entry.time, transport: proposal.transport)
        }
    }

    func transitions(after time: TimeInterval) -> [RigTransition] {
        transitionLog.filter { $0.time > time }
    }

    func clientEffects(at time: TimeInterval) -> [SessionEffect] {
        clientLog.filter { $0.time == time }.map(\.effect)
    }

    func clientEffects(after time: TimeInterval) -> [SessionEffect] {
        clientLog.filter { $0.time > time }.map(\.effect)
    }

    // MARK: Plumbing

    private func run(_ actions: Action...) {
        queue.append(contentsOf: actions)
        pump()
    }

    private func pump() {
        var steps = 0
        while !queue.isEmpty {
            steps += 1
            precondition(steps < 10_000, "message loop did not settle")
            perform(queue.removeFirst())
        }
    }

    private func perform(_ action: Action) {
        switch action {
        case .client(let event):
            let effects = coordinator.handle(event, now: now)
            carryClient(effects)
        case .gateway(let event):
            let effects = gateway.handle(event, now: now)
            carryGateway(effects)
        case .linkReady(let kind, let due):
            guard pendingLinks[kind] == due else { return }  // closed or reopened since
            pendingLinks.removeValue(forKey: kind)
            openLinks.insert(kind)
            queue.append(.client(.dataReady(kind)))
            queue.append(.gateway(.dataLinkBound(kind)))
        case .linkFailed(let kind, let due):
            guard pendingLinks[kind] == due else { return }
            pendingLinks.removeValue(forKey: kind)
            queue.append(.client(.dataFailed(kind)))
        }
        noteTransition()
    }

    private func carryClient(_ effects: [SessionEffect]) {
        for effect in effects {
            clientLog.append(RigEffect(time: now, effect: effect))
            switch effect {
            case .connectControl(let peer):
                if controlReachable {
                    queue.append(.gateway(.controlConnected))
                    queue.append(.client(.controlConnected(peer)))
                } else {
                    queue.append(.client(.controlLost))
                }
            case .authenticate(let peer):
                if holdAuthentication {
                    heldAuthentication = peer
                } else {
                    queue.append(.gateway(.clientAuthenticated(mac)))
                    queue.append(.client(.peerAuthenticated(peer)))
                }
            case .send(let message):
                queue.append(.gateway(.received(wire(message))))
            case .openData(let kind):
                let due = now + linkSetup
                pendingLinks[kind] = due
                schedule(at: due, failingLinks.contains(kind) ? .linkFailed(kind, due) : .linkReady(kind, due))
            case .closeData(let kind):
                pendingLinks.removeValue(forKey: kind)
                if openLinks.remove(kind) != nil { queue.append(.gateway(.dataLinkClosed(kind))) }
            case .disconnectControl:
                queue.append(.gateway(.controlLost))
            case .wake(let time):
                schedule(at: time, .client(.tick))
            }
        }
    }

    private func carryGateway(_ effects: [GatewayEffect]) {
        for effect in effects {
            gatewayLog.append(RigGatewayEffect(time: now, effect: effect))
            switch effect {
            case .send(let message):
                if holdGatewayAdverts, case .capabilities = message {
                    heldAdverts.append(wire(message))
                } else {
                    queue.append(.client(.received(wire(message))))
                }
            case .closeData(let kind):
                // The phone tore down its end of a link the Mac still holds.
                if openLinks.remove(kind) != nil { queue.append(.client(.dataFailed(kind))) }
            case .disconnectControl:
                queue.append(.client(.controlLost))
            case .wake(let time):
                schedule(at: time, .gateway(.tick))
            case .startAdvertising, .stopAdvertising, .armData:
                break
            }
        }
    }

    private func wire(_ message: ControlMessage) -> ControlMessage {
        do {
            return try ControlCodec.decode(ControlCodec.encode(message))
        } catch {
            XCTFail("control message did not round-trip: \(error)")
            return message
        }
    }

    private func schedule(at time: TimeInterval, _ action: Action) {
        timerOrder += 1
        timers.append(Scheduled(time: time, order: timerOrder, action: action))
    }

    private func nextTimer(notAfter limit: TimeInterval) -> Int? {
        var best: Int?
        for (index, timer) in timers.enumerated() where timer.time <= limit {
            guard let current = best else {
                best = index
                continue
            }
            let other = timers[current]
            if timer.time < other.time || (timer.time == other.time && timer.order < other.order) {
                best = index
            }
        }
        return best
    }

    private func noteTransition() {
        let current = coordinator.machine.active
        guard current != lastActive else { return }
        lastActive = current
        transitionLog.append(RigTransition(time: now, transport: current))
    }
}

// MARK: - Workload replays (D1.2, U1.1)

/// End-to-end replays: real coordinator, session machine, policy and gateway, fake clock.
/// Expected times follow from the D03 hypotheses in `PolicyConfiguration` and
/// `SessionConfiguration` defaults, a 0.5 s link setup and jitter fixed at 0.5.
final class WorkloadReplayTests: XCTestCase {

    // (1) and (2)

    func testSustainedLowDemandDemotesMakeBeforeBreakThenSustainedDemandPromotesBack() {
        let rig = CoordinatorRig()
        rig.start()
        rig.advance(to: 0.5)
        XCTAssertEqual(rig.status, .online(.peerWiFi), "Auto starts on peer Wi-Fi")
        XCTAssertEqual(rig.transitions(after: -1), [RigTransition(time: 0.5, transport: .peerWiFi)])

        // Under 10 KB/s from t = 1: the 60 s window completes at t = 61.
        rig.replay(from: 1, through: 60) { _ in RigLoad(2_000) }
        XCTAssertEqual(rig.proposalLog(after: 0), [], "no demotion before 60 s of low demand")
        XCTAssertEqual(rig.active, .peerWiFi)

        let demote = rig.demand(2_000, at: 61)
        XCTAssertEqual(proposals(demote).map(\.transport), [.bluetooth])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .demote)
        XCTAssertEqual(rig.coordinator.machine.candidate, .bluetooth, "the phone accepted over BLE control")
        XCTAssertEqual(rig.active, .peerWiFi, "peer Wi-Fi keeps carrying data while BLE comes up")
        XCTAssertTrue(rig.clientEffects(at: 61).contains(.openData(.bluetooth)))
        XCTAssertFalse(rig.clientEffects(at: 61).contains(.closeData(.peerWiFi)))
        XCTAssertTrue(rig.openLinks.contains(.peerWiFi))

        rig.advance(to: 61.5)
        XCTAssertEqual(rig.clientEffects(at: 61.5), [.closeData(.peerWiFi)], "Wi-Fi closes only once BLE is ready")
        XCTAssertFalse(rig.clientLog.contains { $0.time < 61.5 && $0.effect == .closeData(.peerWiFi) })
        XCTAssertEqual(rig.status, .online(.bluetooth))
        XCTAssertEqual(rig.gateway.status, .serving(rig.mac, .bluetooth))
        XCTAssertEqual(rig.openLinks, [.bluetooth])

        // Above 30 KB/s from t = 62: sustained for 3 s at t = 65.
        rig.replay(from: 62, through: 64) { _ in RigLoad(50_000) }
        XCTAssertEqual(rig.proposalLog(after: 61), [], "no promotion before 3 s above the threshold")
        let promote = rig.demand(50_000, at: 65)
        XCTAssertEqual(proposals(promote).map(\.transport), [.peerWiFi])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.sustainedDemand))
        XCTAssertEqual(rig.active, .bluetooth, "BLE keeps carrying data while peer Wi-Fi comes up")
        rig.advance(to: 65.5)
        XCTAssertEqual(rig.clientEffects(at: 65.5), [.closeData(.bluetooth)])
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.transitions(after: 0.5), [RigTransition(time: 61.5, transport: .bluetooth),
                                                     RigTransition(time: 65.5, transport: .peerWiFi)])
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 0)
    }

    func testDemotionWaitsForTheHighSpeedDwell() {
        var config = PolicyConfiguration()
        config.demoteSustain = 10  // so the 30 s dwell, measured from readiness at 0.5, binds
        let rig = CoordinatorRig(policy: config)
        rig.start()
        rig.replay(from: 1, through: 30) { _ in RigLoad(0) }
        XCTAssertEqual(rig.proposalLog(after: 0), [], "low for 29 s but only 29.5 s on peer Wi-Fi")
        XCTAssertEqual(proposals(rig.demand(0, at: 31)).map(\.transport), [.bluetooth])
    }

    // (3)

    func testTwoSecondBurstsNeverPromoteButAThreeSecondBurstDoes() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        XCTAssertEqual(rig.status, .online(.bluetooth))
        // Every 20 s, a burst of 80 KB/s lasting 2 s (five samples, 0.5 s apart).
        rig.replay(from: 2, through: 300, every: 0.5) { t in
            let phase = (t - 2).truncatingRemainder(dividingBy: 20)
            return RigLoad(phase >= 8 && phase <= 10 ? 80_000 : 2_000)
        }
        XCTAssertEqual(rig.proposalLog(after: 1), [])
        XCTAssertEqual(rig.transitions(after: 1), [])

        rig.replay(from: 300.5, through: 303.5, every: 0.5) { _ in RigLoad(80_000) }
        XCTAssertEqual(rig.proposalLog(after: 1), [RigProposal(time: 303.5, transport: .peerWiFi)])
    }

    // (4)

    func testQueueAbove64KiBPromotesImmediately() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        XCTAssertEqual(rig.demand(1_000, queued: 65_536, at: 2), [])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .stay)
        let effects = rig.demand(1_000, queued: 65_537, at: 2.5)
        XCTAssertEqual(proposals(effects).map(\.transport), [.peerWiFi])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.queueBacklog))
        rig.advance(to: 3)
        XCTAssertEqual(rig.clientEffects(at: 3), [.closeData(.bluetooth)])
        XCTAssertEqual(rig.status, .online(.peerWiFi))
    }

    // (5)

    func testFailedPromotionsBackOffWithinBoundsAndKeepBLE() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.failingLinks = [.peerWiFi]  // the phone accepts, but the AWDL link never comes up
        rig.replay(from: 2, through: 300, every: 0.5) { _ in RigLoad(1_000, queued: 100_000) }

        let attempts = rig.proposalLog(after: 1).map(\.time)
        XCTAssertEqual(attempts, [2, 3.5, 5.5, 9, 15.5, 28, 52.5, 98, 143.5])
        XCTAssertEqual(Set(rig.proposalLog(after: 1).map(\.transport)), [.peerWiFi])
        // Each attempt fails 0.5 s after it starts; the wait before the next is the backoff.
        let gaps = zip(attempts, attempts.dropFirst()).map { $1 - ($0 + 0.5) }
        XCTAssertEqual(gaps, [1, 1.5, 3, 6, 12, 24, 45, 45])
        for gap in gaps {
            XCTAssertGreaterThanOrEqual(gap, 1)
            XCTAssertLessThanOrEqual(gap, 60)
        }
        // Eight delays, then the budget is spent until peer Wi-Fi next becomes active.
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 9)
        XCTAssertEqual(rig.coordinator.policy.promotionRetryNotBefore, Double.infinity)

        // The working path was never touched.
        XCTAssertEqual(rig.transitions(after: 1), [])
        XCTAssertFalse(rig.clientLog.contains { $0.effect == .closeData(.bluetooth) })
        XCTAssertEqual(rig.status, .online(.bluetooth))
        XCTAssertEqual(rig.gatewayLog.filter { $0.effect == .armData(.peerWiFi) }.count, 9)
    }

    // (6)

    func testRapidlyAlternatingDemandOnBLEForTenMinutesNeverMoves() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.replay(from: 2, through: 601) { t in RigLoad(Int(t) % 2 == 0 ? 60_000 : 2_000) }
        XCTAssertEqual(rig.proposalLog(after: 1), [])
        XCTAssertEqual(rig.transitions(after: 1), [])
    }

    func testRapidlyAlternatingDemandOnPeerWiFiForTenMinutesNeverMoves() {
        let rig = CoordinatorRig()
        rig.start()
        rig.replay(from: 1, through: 600) { t in RigLoad(Int(t) % 2 == 0 ? 60_000 : 2_000) }
        XCTAssertEqual(rig.proposalLog(after: 0), [])
        XCTAssertEqual(rig.transitions(after: 0.5), [])
    }

    func testFiveSecondSquareWaveForTenMinutesMovesExactlyOnce() {
        // High phases of 5 s exceed the 3 s promotion window once; low phases of 5 s never
        // reach the 60 s demotion window, so the rules allow exactly one transition.
        let rig = CoordinatorRig.onBluetoothInAuto()
        rig.replay(from: 2, through: 601) { t in RigLoad((Int(t) - 2) / 5 % 2 == 0 ? 60_000 : 2_000) }
        XCTAssertEqual(rig.proposalLog(after: 1), [RigProposal(time: 5, transport: .peerWiFi)])
        XCTAssertEqual(rig.transitions(after: 1), [RigTransition(time: 5.5, transport: .peerWiFi)])
    }

    func testAdversarialCycleIsBoundedByTheDemotionWindow() {
        // 61 s low then 4 s high, repeated: the slowest pattern that defeats hysteresis.
        // Each 65 s cycle demotes at second 60 and promotes 4 s later, so ten minutes from
        // t = 1 hold nine demotions and nine promotions, never more.
        let rig = CoordinatorRig()
        rig.start()
        rig.replay(from: 1, through: 600) { t in
            RigLoad((Int(t) - 1) % 65 < 61 ? 2_000 : 60_000)
        }
        let moves = rig.transitions(after: 0.5)
        XCTAssertEqual(moves.count, 18)
        for cycle in 0..<9 {
            let start = 65 * Double(cycle)
            XCTAssertEqual(moves[2 * cycle], RigTransition(time: start + 61.5, transport: .bluetooth))
            XCTAssertEqual(moves[2 * cycle + 1], RigTransition(time: start + 65.5, transport: .peerWiFi))
        }
        let demotions = moves.filter { $0.transport == .bluetooth }.map(\.time)
        for (earlier, later) in zip(demotions, demotions.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, 60)
        }
    }

    // (7)

    func testPeerWiFiFailureFallsBackToBLEAtOnceRegardlessOfDwell() {
        let rig = CoordinatorRig()
        rig.start()
        rig.replay(from: 1, through: 4) { _ in RigLoad(60_000) }
        rig.advance(to: 5)
        rig.failLink(.peerWiFi)  // dwell would hold a demand-based move until t = 30.5
        let atFailure = rig.clientEffects(at: 5)
        XCTAssertEqual(proposals(atFailure).map(\.transport), [.bluetooth])
        // The only wakes are the BLE proposal's answer deadline (D1.6) and BLE's own setup
        // deadline (D1.5), scheduled when the phone accepted it.
        XCTAssertEqual(atFailure.filter { if case .wake = $0 { return true }; return false },
                       [.wake(at: 5 + ControlDeadlines().proposalAnswerSeconds),
                        .wake(at: 5 + DataSetupDeadlines().seconds(for: .bluetooth))],
                       "fallback does not wait for a retry timer")
        rig.advance(to: 5.5)
        XCTAssertEqual(rig.status, .online(.bluetooth))
        XCTAssertEqual(rig.coordinator.failedPromotionCount, 0, "a working link failing is not a failed promotion")

        // Demand is still high: the policy returns to peer Wi-Fi on its own terms, 3 s of
        // sustained demand measured from BLE becoming active.
        rig.replay(from: 6, through: 9) { _ in RigLoad(60_000) }
        XCTAssertEqual(rig.proposalLog(after: 5), [RigProposal(time: 9, transport: .peerWiFi)])
        rig.advance(to: 9.5)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
    }

    // (8)

    func testChargingCableNeverChangesTransportInAuto() {
        let rig = CoordinatorRig()
        rig.start()
        rig.demand(2_000, at: 1)
        rig.advance(to: 1.5)
        rig.setCable(true)
        rig.replay(from: 2, through: 100) { _ in RigLoad(2_000) }
        rig.replay(from: 101, through: 200) { _ in RigLoad(80_000, queued: 200_000) }
        var cableIn = true
        for second in 201...600 {
            if second % 7 == 0 {
                rig.advance(to: Double(second) - 0.5)
                cableIn.toggle()
                rig.setCable(cableIn)
            }
            rig.demand(20_000, at: Double(second))
        }
        // Only demand moved data, and only between the wireless transports.
        XCTAssertEqual(rig.transitions(after: 0.5), [RigTransition(time: 61.5, transport: .bluetooth),
                                                     RigTransition(time: 101.5, transport: .peerWiFi)])
        XCTAssertFalse(rig.proposalLog(after: -1).contains { $0.transport == .usb })
        XCTAssertFalse(rig.clientLog.contains { $0.effect == .openData(.usb) })
        XCTAssertFalse(rig.gatewayLog.contains { $0.effect == .armData(.usb) })
        XCTAssertEqual(rig.status, .online(.peerWiFi))
    }

    // (9)

    func testUSBOnlyWorksOnlyAfterAuthorizationAndDetachGoesOfflineWithoutWirelessFallback() {
        let rig = CoordinatorRig(mode: .usbOnly)
        rig.setCable(true)
        rig.holdAuthentication = true
        rig.start()
        XCTAssertEqual(rig.status, .authenticating)
        XCTAssertEqual(rig.proposalLog(after: -1), [], "nothing proposed before authentication")

        // A cable link that shows up on its own is refused on both ends.
        rig.advance(to: 1)
        rig.offerUnagreedLink(.usb)
        XCTAssertEqual(rig.clientEffects(at: 1), [.closeData(.usb)])
        XCTAssertTrue(rig.gatewayLog.contains(RigGatewayEffect(time: 1, effect: .closeData(.usb))))
        XCTAssertEqual(rig.demand(200_000, queued: 200_000, at: 1.5), [])
        XCTAssertEqual(rig.status, .authenticating)

        rig.advance(to: 2)
        rig.completeAuthentication()
        XCTAssertEqual(rig.proposalLog(after: -1), [RigProposal(time: 2, transport: .usb)])
        rig.advance(to: 2.5)
        XCTAssertEqual(rig.status, .online(.usb))
        XCTAssertEqual(rig.gateway.status, .serving(rig.mac, .usb))

        // Demand never moves a manual USB selection.
        rig.replay(from: 3, through: 122) { t in
            Int(t) % 2 == 0 ? RigLoad(200_000, queued: 200_000) : RigLoad(0)
        }
        XCTAssertEqual(rig.proposalLog(after: 2.5), [])

        // Detach: offline with a reason, and no wireless path is opened or proposed.
        rig.advance(to: 130)
        rig.setCable(false)
        XCTAssertEqual(rig.status, .offline(.cableDetached))
        rig.replay(from: 131, through: 190) { _ in RigLoad(200_000, queued: 200_000) }
        XCTAssertEqual(rig.proposalLog(after: 2.5), [])
        XCTAssertFalse(rig.clientEffects(after: 2.5).contains { if case .openData = $0 { return true }; return false })
        XCTAssertEqual(rig.status, .offline(.cableDetached))

        // An explicit return to Auto renegotiates wireless through BLE control.
        rig.advance(to: 200)
        rig.user(.userSelectMode(.auto))
        XCTAssertEqual(rig.proposalLog(after: 190), [RigProposal(time: 200, transport: .peerWiFi)])
        rig.advance(to: 200.5)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
    }

    func testUntrustedCableIsRefusedByThePhoneWithoutWirelessFallback() {
        let rig = CoordinatorRig(mode: .usbOnly)
        rig.setCable(true, phoneSeesIt: false)
        rig.start()
        XCTAssertEqual(rig.proposalLog(after: -1), [RigProposal(time: 0, transport: .usb)])
        XCTAssertEqual(rig.status, .offline(.peerRejectedMode("no cable")))
        rig.replay(from: 1, through: 9) { _ in RigLoad(200_000, queued: 200_000) }
        XCTAssertEqual(rig.proposalLog(after: 0), [])
        XCTAssertFalse(rig.clientLog.contains { if case .openData = $0.effect { return true }; return false })
        XCTAssertFalse(rig.gatewayLog.contains { if case .armData = $0.effect { return true }; return false })

        // Trusting and re-plugging is an explicit retry.
        rig.advance(to: 10)
        rig.setCable(true)
        rig.advance(to: 10.5)
        XCTAssertEqual(rig.status, .online(.usb))
    }

    func testCableReconnectStormStaysOnUSBOnly() {
        let rig = CoordinatorRig(mode: .usbOnly)
        rig.setCable(true)
        rig.start()
        rig.advance(to: 0.5)
        XCTAssertEqual(rig.status, .online(.usb))
        for cycle in 0..<10 {
            let t = 10 + 2 * Double(cycle)
            rig.advance(to: t)
            rig.setCable(false)
            XCTAssertEqual(rig.status, .offline(.cableDetached))
            rig.advance(to: t + 0.25)
            rig.setCable(true)
            rig.advance(to: t + 0.75)
            XCTAssertEqual(rig.status, .online(.usb))
        }
        let proposed = rig.proposalLog(after: -1)
        XCTAssertEqual(proposed.count, 11)
        XCTAssertEqual(Set(proposed.map(\.transport)), [.usb])
        XCTAssertFalse(rig.clientLog.contains { $0.effect == .openData(.peerWiFi) || $0.effect == .openData(.bluetooth) })
        XCTAssertEqual(rig.gateway.status, .serving(rig.mac, .usb))
    }

    // (10)

    func testBluetoothOnlyIgnoresDemand() {
        let rig = CoordinatorRig(mode: .bluetoothOnly)
        rig.start()
        rig.replay(from: 1, through: 120) { _ in RigLoad(200_000, queued: 200_000) }
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.queueBacklog), "the policy would promote")
        XCTAssertEqual(rig.proposalLog(after: 0), [], "but a manual selection is never moved")
        XCTAssertEqual(rig.status, .online(.bluetooth))
    }

    func testPeerWiFiOnlyIgnoresDemandUntilTheUserPicksAuto() {
        let rig = CoordinatorRig(mode: .peerWiFiOnly)
        rig.start()
        rig.replay(from: 1, through: 200) { _ in RigLoad(0) }
        XCTAssertEqual(rig.coordinator.lastRecommendation, .demote, "the policy would demote")
        XCTAssertEqual(rig.proposalLog(after: 0), [])
        XCTAssertEqual(rig.status, .online(.peerWiFi))

        // Demand was measured throughout, so Auto acts on it at the next sample.
        rig.advance(to: 201)
        rig.user(.userSelectMode(.auto))
        XCTAssertEqual(rig.proposalLog(after: 0), [], "picking Auto keeps the agreed path")
        XCTAssertEqual(proposals(rig.demand(0, at: 202)).map(\.transport), [.bluetooth])
    }

    // (11)

    func testControlLossFreezesRecommendationsUntilControlReturns() {
        let rig = CoordinatorRig()
        rig.start()
        rig.replay(from: 1, through: 55) { _ in RigLoad(2_000) }
        rig.advance(to: 55.5)
        rig.controlReachable = false
        rig.loseControl()
        XCTAssertEqual(rig.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1))

        // Recovery attempts at 56.5, 58 and 61 fail; the one at 67 succeeds.
        for second in 56...66 {
            if second == 64 { rig.controlReachable = true }
            XCTAssertEqual(rig.demand(2_000, at: Double(second)), [], "t=\(second)")
        }
        XCTAssertEqual(rig.coordinator.lastRecommendation, .demote, "due since t = 61, but frozen")
        XCTAssertEqual(rig.status, .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 4))
        XCTAssertEqual(rig.proposalLog(after: 0), [])
        XCTAssertEqual(rig.active, .peerWiFi)

        // Control and authentication return at 67; the held demotion proceeds through it.
        let resumed = rig.demand(2_000, at: 67)
        XCTAssertEqual(proposals(resumed).map(\.transport), [.bluetooth])
        rig.advance(to: 67.5)
        XCTAssertEqual(rig.status, .online(.bluetooth))
        XCTAssertEqual(rig.transitions(after: 0.5), [RigTransition(time: 67.5, transport: .bluetooth)])
    }

    // MARK: - Gateway-side demand (D1.3)

    /// A heavy download that only the gateway can see: the Internet delivers 60 KB/s to the
    /// phone for this Mac, BLE carries 5 KB/s of it, and the rest waits on the phone below the
    /// 64 KiB backlog trigger with the oldest byte 0.3 s old (below the 0.5 s delay trigger).
    /// The Mac's counters alone show 5 KB/s; the gateway's reports show the real offered load,
    /// so the D03 sustained-demand trigger fires: above 30 KB/s for 3 s. From the start of the
    /// download that takes at most 3 s plus one gateway report interval plus one sample interval.
    func testHeavyDownloadSeenOnlyByTheGatewayPromotesWithinTheD03Window() throws {
        let rig = CoordinatorRig.onBluetoothInAuto()   // BLE since 0.5, Auto from 1
        rig.gatewaySample(GatewayDemandReading(time: 1.25, bytesFromInternet: 0))   // idle baseline report
        rig.record(DemandReading(time: 2, bytesFromApps: 0, bytesForApps: 0))      // the Mac's baseline
        let start: TimeInterval = 2
        var measurements: [DemandMeasurement] = []
        for second in 2...6 {
            let t = Double(second)
            rig.gatewaySample(GatewayDemandReading(time: t + 0.25, bytesFromInternet: UInt64((t + 0.25 - start) * 60_000),
                                                   queuedBytes: 40_000, oldestQueuedAge: 0.3))
            let step = rig.record(DemandReading(time: t + 1, bytesFromApps: 0,
                                                bytesForApps: UInt64((t + 1 - start) * 5_000)))
            measurements.append(try XCTUnwrap(step.measurement))
        }
        XCTAssertEqual(measurements.map { $0.sample.time }, [3, 4, 5, 6, 7])
        XCTAssertEqual(measurements.map { $0.downlinkBytesPerSecond }, [15_000, 60_000, 60_000, 60_000, 60_000],
                       "the gateway's Internet-side rate; 15 000 in the first, quarter-second span")
        XCTAssertTrue(measurements.allSatisfy { $0.includesGatewayReport && $0.sample.queuedBytes == 40_000 })
        XCTAssertTrue(measurements.allSatisfy { ($0.sample.interactiveLatency ?? 0) < 0.5 }, "not a latency promotion")

        let proposed = rig.proposalLog(after: 1)
        XCTAssertEqual(proposed, [RigProposal(time: 7, transport: .peerWiFi)])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .promote(.sustainedDemand))
        let promotedAt = try XCTUnwrap(proposed.first).time
        XCTAssertLessThanOrEqual(promotedAt - start, 3 + 1 + 1, "D03 window plus report and sample intervals")
        XCTAssertEqual(rig.status, .online(.bluetooth), "BLE keeps carrying data until peer Wi-Fi is ready")

        rig.advance(to: 7.5)
        XCTAssertEqual(rig.status, .online(.peerWiFi))
        XCTAssertEqual(rig.clientEffects(at: 7.5), [.closeData(.bluetooth)], "make before break")
        XCTAssertGreaterThan(rig.coordinator.probe.answered, 0, "the phone answered the Mac's BLE control pings")
    }

    /// The same download measured only on the Mac never promotes: the limit D16 described.
    func testTheSameDownloadWithoutGatewayReportsNeverPromotes() {
        let rig = CoordinatorRig.onBluetoothInAuto()
        for second in 2...40 {
            let t = Double(second)
            rig.record(DemandReading(time: t, bytesFromApps: 0, bytesForApps: UInt64((t - 2) * 5_000)))
        }
        XCTAssertEqual(rig.proposalLog(after: 1), [])
        XCTAssertEqual(rig.coordinator.lastRecommendation, .stay)
        XCTAssertEqual(rig.status, .online(.bluetooth))
    }
}
