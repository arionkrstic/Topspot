import Foundation
import XCTest
import TopspotCore

// MARK: - Model-based soak testing (D1.4)
//
// A simulated two-ended world: a Mac-side `TransportCoordinator` (real `SessionMachine`,
// `TransportPolicy`, `DemandMeter` and probe) and an iPhone-side `GatewayMachine`, joined by an
// in-memory BLE control link that carries every message through `ControlCodec`, and by data links
// with setup delays and injectable failures. The clock is fake and a scheduler fires wakes, link
// setups and message deliveries in time order. A seeded generator drives hundreds of random
// scenarios: user mode changes, connect and disconnect, Bluetooth power and range, control loss
// at any moment, slow authentication, cables, cellular loss, data-link setup failures and
// failures mid-transfer, light, heavy and bursty demand with gateway demand reports and BLE
// control pings, gateway stop and start, and revocation. After every handled event the world
// checks the invariants of docs/DESIGN.md D03, D13, D16 and D18 on each end, and after every step
// it checks that the two ends and the links agree and that no candidate or armed data path
// outlives its setup deadline (D1.5). An opt-in fault, stalled setups, makes some data links
// never complete: the iPhone either gives up and releases its arm without telling the Mac (its
// peer Wi-Fi dialer exhausted) or keeps waiting, and only the deadlines can clear them.
// Two more opt-in faults exercise the control-plane deadlines (D1.6): silent handshakes, where
// the iPhone accepts a BLE connection and never answers the handshake, and lost decisions, where
// a mode decision never reaches the Mac. After every step no connected control link on either
// end stays unauthenticated past its authentication deadline, and no proposal stays pending past
// its answer deadline. A further opt-in fault, unanswered connections, leaves some BLE control
// connection attempts open with no gateway ever found (the iPhone is gone); after every step no
// attempt is older than its connection deadline (D1.6), and each miss stops the attempt and counts
// against the recovery budget. Every opt-in fault draws from the generator only when it is
// enabled, so the default scenarios are drawn exactly as before.
//
// Everything is deterministic: scenario `n` of a family always uses the same seed, and a failure
// names the seed, the step and the recent events. To replay one, run
// `SoakWorld(seed:family:).run(steps:)` with the reported values (see `SoakTests.replay`).
// Simulated only: no radio, timing or lifecycle behaviour of real devices is exercised.

/// SplitMix64: the same seed gives the same scenario on every platform and run.
struct SoakRandom: RandomSource {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A value in `0..<bound`, or 0 when the bound is not positive.
    mutating func below(_ bound: Int) -> Int {
        guard bound > 0 else { return 0 }
        return Int(next() % UInt64(bound))
    }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }

    /// A value in `0..<1` with 53 random bits.
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }

    mutating func nextUnit() -> Double { unit() }

    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
}

enum SoakFamily: String {
    /// Every kind of fault and user action, in every mode.
    case faults
    /// Auto only, no faults: demand alone flaps between light, heavy and bursty.
    case demand
}

struct SoakViolation: Error, CustomStringConvertible {
    let description: String
}

/// What one scenario exercised, so a run that silently stops reaching interesting states fails.
struct SoakStats {
    var messages = 0
    var proposals = 0
    var transitions = 0
    var onlineSteps = 0
    var usbOnlineSteps = 0
    var recoveringWithDataSteps = 0
    var policyPromotions = 0
    var policyDemotions = 0
    var graceCloses = 0
    var switches = 0
    var rejections = 0
    /// Data-link setups the stalled-setup fault left hanging.
    var stalledSetups = 0
    /// Candidates the Mac closed at their setup deadline (D1.5).
    var setupTimeouts = 0
    /// Armed paths the iPhone disarmed at their setup deadline (D1.5).
    var gatewaySetupTimeouts = 0
    /// Handshakes the silent-handshake fault left unanswered (D1.6).
    var silentHandshakes = 0
    /// Mode decisions the lost-decision fault dropped (D1.6).
    var lostDecisions = 0
    /// Control links the Mac dropped at their authentication deadline (D1.6).
    var authenticationTimeouts = 0
    /// Control links the iPhone dropped at their authentication deadline (D1.6).
    var gatewayAuthenticationTimeouts = 0
    /// Proposals the Mac dropped as unanswered at their deadline (D1.6).
    var proposalTimeouts = 0
    /// Connection attempts the unanswered-connection fault left open (D1.6).
    var unansweredConnections = 0
    /// Connection attempts the Mac stopped at their connection deadline (D1.6).
    var connectTimeouts = 0

    mutating func add(_ other: SoakStats) {
        messages += other.messages
        proposals += other.proposals
        transitions += other.transitions
        onlineSteps += other.onlineSteps
        usbOnlineSteps += other.usbOnlineSteps
        recoveringWithDataSteps += other.recoveringWithDataSteps
        policyPromotions += other.policyPromotions
        policyDemotions += other.policyDemotions
        graceCloses += other.graceCloses
        switches += other.switches
        rejections += other.rejections
        stalledSetups += other.stalledSetups
        setupTimeouts += other.setupTimeouts
        gatewaySetupTimeouts += other.gatewaySetupTimeouts
        silentHandshakes += other.silentHandshakes
        lostDecisions += other.lostDecisions
        authenticationTimeouts += other.authenticationTimeouts
        gatewayAuthenticationTimeouts += other.gatewayAuthenticationTimeouts
        proposalTimeouts += other.proposalTimeouts
        unansweredConnections += other.unansweredConnections
        connectTimeouts += other.connectTimeouts
    }
}

private let soakMac = PeerID("soak-mac")
private let soakPhone = PeerID("soak-phone")
/// `SessionConfiguration` and `GatewayMachine` default: 30 s of live data without control.
private let soakGrace: TimeInterval = 30
private let soakModes: [DataMode] = [.auto, .bluetoothOnly, .peerWiFiOnly, .usbOnly]
private let soakEpsilon: TimeInterval = 1e-9

private enum SoakProfile: CaseIterable {
    case idle, light, heavy, backlog, bursty, gatewayDownload
}

/// Offered load for one second: the Mac's counters and queue, and the gateway's.
private struct SoakLoad {
    var up: UInt64
    var down: UInt64
    var queued: Int
    var age: TimeInterval
    var internet: UInt64
    var gatewayQueued: Int
    var gatewayAge: TimeInterval
}

private enum SoakAction {
    case client(SessionEvent)
    case gateway(GatewayEvent)
    case connectDone(Int)
    case authDone(Int)
    case deliver(generation: Int, toGateway: Bool, bytes: Data)
    case linkClose(generation: Int, byGateway: Bool)
    case setupDone(TransportKind, Int)
    case reading
    case gatewaySample
}

private struct SoakTimer {
    let time: TimeInterval
    let order: Int
    let action: SoakAction
}

private enum SoakControlLink {
    case down, connecting, up
}

private struct SoakDataLink {
    var up: Bool
    let id: Int
    /// The stalled-setup fault: this link never completes on the Mac.
    var stalled = false
}

private enum SoakLogEntry {
    case client(TimeInterval, SessionEvent)
    case gateway(TimeInterval, GatewayEvent)
    case reading(TimeInterval)
    case world(TimeInterval, String)
}

private enum SoakCause {
    case event(SessionEvent)
    case reading
}

private struct SoakClientSnapshot {
    let active: TransportKind?
    let candidate: TransportKind?
    let pending: ModeProposal?
    let mode: DataMode
    let authorized: Bool
    let target: PeerID?
    let negotiating: Bool
    let setupTimeouts: Int
    let controlUp: Bool
    let authenticationTimeouts: Int
    let proposalTimeouts: Int
    let controlConnecting: Bool
    let connectTimeouts: Int

    init(_ machine: SessionMachine<SoakRandom>) {
        active = machine.active
        candidate = machine.candidate
        pending = machine.pendingProposal
        mode = machine.mode
        authorized = machine.authorized
        target = machine.target
        negotiating = machine.peerMessagesAccepted
        setupTimeouts = machine.dataSetupTimeouts
        controlUp = machine.controlUp
        authenticationTimeouts = machine.authenticationTimeouts
        proposalTimeouts = machine.proposalTimeouts
        controlConnecting = machine.controlConnecting
        connectTimeouts = machine.connectTimeouts
    }
}

final class SoakWorld {
    let seed: UInt64
    let family: SoakFamily
    private(set) var coordinator: TransportCoordinator<SoakRandom>
    private(set) var gateway: GatewayMachine
    private(set) var now: TimeInterval = 0
    private(set) var step = -1
    private(set) var stats = SoakStats()

    private var rng: SoakRandom
    /// W2.3 recovery switches for the Mac's machine; `.control` unless a variant soak sets them.
    let recovery: RecoverySettings
    /// Adds a fault the default soak never draws: the BLE control link stays up but carries
    /// nothing in either direction, as when one end's process stops answering.
    private let silentLinks: Bool
    /// Adds a fault the default soak never draws: a data link whose setup never completes.
    private let stalledSetups: Bool
    /// Adds a fault the default soak never draws: the iPhone accepts a BLE control connection
    /// and never answers the handshake (D1.6).
    private let silentHandshakes: Bool
    /// Adds a fault the default soak never draws: a mode decision is lost on its way to the Mac (D1.6).
    private let lostDecisions: Bool
    /// Adds a fault the default soak never draws: a BLE control connection attempt finds no
    /// gateway and never completes, until the Mac stops it (D1.6 connection deadline).
    private let unansweredConnections: Bool
    /// Default setup deadlines, as both machines in this world use them (D1.5).
    private let deadlines = DataSetupDeadlines()
    /// Default control-plane deadlines, as both machines in this world use them (D1.6).
    private let controlDeadlines = ControlDeadlines()
    /// When each end's current control link came up, and when the Mac's pending proposal was sent.
    private var macControlUpAt = -Double.infinity
    /// When the Mac's current control connection attempt started.
    private var macConnectStartedAt = -Double.infinity
    private var gatewayControlUpAt = -Double.infinity
    private var proposalSentAt = -Double.infinity
    /// The control link generation that is silent, if any, and since when.
    private var silentGeneration: Int?
    private var silentSince: TimeInterval = 0
    private var lastAuthenticatedAt: TimeInterval = 0
    private let latency: TimeInterval
    private let connectDelay: TimeInterval
    private let authDelay: TimeInterval
    private let setupFailPercent: Int

    private var timers: [SoakTimer] = []
    private var order = 0

    // Environment.
    private var bleOn = true
    private var inRange = true
    private var slowAuth = false
    private var wifiWorks = true
    private var cable: Bool
    private var gatewaySeesCable = false
    private var gatewayPaired = true
    private var profile: SoakProfile = .light
    private var bytesFromApps: UInt64 = 0
    private var bytesForApps: UInt64 = 0
    private var bytesFromInternet: UInt64 = 0

    // The BLE control link. Messages carry the generation they were sent on and are dropped
    // if that link has ended; a requested disconnect lets queued messages through first.
    private var generation = 0
    private var link: SoakControlLink = .down
    private var closing = false
    private var gatewaySeesLink = false
    private var tailToGateway: TimeInterval = 0
    private var tailToClient: TimeInterval = 0

    private var links: [TransportKind: SoakDataLink] = [:]
    private var linkIDs = 0

    // Invariant bookkeeping.
    private var lastNegotiatingAt = -Double.infinity
    /// Mirror of the gateway's private "client authenticated on this control link" flag.
    private var gatewayAuthenticated = false
    private var gatewayLastAuthenticatedAt = -Double.infinity
    /// Mirror of the mode the gateway last learned from settings or an accepted proposal.
    private var gatewayKnownMode: DataMode?
    private var capabilitiesSinceAuthentication = false
    private var recoveryConnects = 0
    private var dataRetryProposals = 0
    /// Proposals made when a candidate missed its deadline, since the last success or user action.
    private var setupFallbacks = 0
    /// When the Mac's current candidate was opened, and when the iPhone last armed a path.
    private var candidateOpenedAt = -Double.infinity
    private var gatewayArmedAt = -Double.infinity
    private var lastBusySampleAt = -Double.infinity
    private var lastPeerWiFiActivation = -Double.infinity
    private var previousActive: TransportKind?
    private var lastNonNilActive: TransportKind?
    private var transitionTimes: [TimeInterval] = []
    private var disconnectDeadlines: [TimeInterval] = []
    private var recent: [SoakLogEntry] = []

    init(seed: UInt64, family: SoakFamily, recovery: RecoverySettings = .control, silentLinks: Bool = false,
         stalledSetups: Bool = false, silentHandshakes: Bool = false, lostDecisions: Bool = false,
         unansweredConnections: Bool = false) {
        self.seed = seed
        self.family = family
        self.recovery = recovery
        self.silentLinks = silentLinks
        self.stalledSetups = stalledSetups
        self.silentHandshakes = silentHandshakes
        self.lostDecisions = lostDecisions
        self.unansweredConnections = unansweredConnections
        var rng = SoakRandom(seed: seed)
        latency = rng.pick([0, 0.02, 0.15])
        connectDelay = rng.pick([0.05, 0.3, 1.0])
        authDelay = rng.pick([0.05, 0.4, 2.0])
        setupFailPercent = family == .demand ? 0 : rng.pick([0, 5, 20])
        let transportChoices: [Set<TransportKind>] = [everything, everything, [.bluetooth, .peerWiFi], [.bluetooth, .usb]]
        let gatewayTransports: Set<TransportKind> = family == .demand ? everything : rng.pick(transportChoices)
        let mode: DataMode = family == .demand ? .auto : rng.pick(soakModes)
        cable = family != .demand && rng.chance(30)
        self.rng = rng
        var configuration = SessionConfiguration()
        configuration.recovery = recovery
        let machine = SessionMachine(pairedPeers: [soakPhone], localTransports: everything, mode: mode,
                                     configuration: configuration, random: SoakRandom(seed: seed ^ 0x5E55))
        coordinator = TransportCoordinator(machine: machine, policy: TransportPolicy(),
                                           random: SoakRandom(seed: seed ^ 0xC0DE))
        gateway = GatewayMachine(pairedClients: [soakMac], localTransports: gatewayTransports)
    }

    private var machine: SessionMachine<SoakRandom> { coordinator.machine }

    // MARK: Running

    /// Runs `steps` random steps, checking every invariant; throws the first violation.
    func run(steps: Int) throws {
        try start()
        for index in 0..<steps {
            step = index
            try advance(to: now + nextStepLength())
            let what = try external()
            try settle()
            try checkAfterStep(what)
            try crossChecks()
        }
    }

    private func start() throws {
        if cable {
            gatewaySeesCable = true
            try gatewayEvent(.usbAttachment(true))
            try clientEvent(.usbAttachment(true))
        }
        try gatewayEvent(.userStart)
        try gatewayEvent(.cellularChanged(true))
        try clientEvent(.bluetoothChanged(.poweredOn))
        try clientEvent(.userConnect(soakPhone))
        schedule(at: 0.25, .reading)
        schedule(at: 0.75, .gatewaySample)
        try settle()
        try crossChecks()
    }

    private func nextStepLength() -> TimeInterval {
        if rng.chance(6) { return 5 + 40 * rng.unit() }
        return 0.05 + 2.0 * rng.unit()
    }

    // MARK: Failure reporting

    private func violation(_ what: String) -> SoakViolation {
        let history = recent.map { entry -> String in
            switch entry {
            case .client(let time, let event): return String(format: "%.3f", time) + " Mac    \(event)"
            case .gateway(let time, let event): return String(format: "%.3f", time) + " iPhone \(event)"
            case .reading(let time): return String(format: "%.3f", time) + " Mac    demand reading"
            case .world(let time, let note): return String(format: "%.3f", time) + " world  \(note)"
            }
        }.joined(separator: "\n    ")
        let seedText = "0x" + String(seed, radix: 16)
        return SoakViolation(description: """
            \(family.rawValue) seed \(seedText) step \(step) t=\(String(format: "%.3f", now)): \(what)
              replay: SoakWorld(seed: \(seedText), family: .\(family.rawValue)).run(steps: \(step + 1))
              recent events:
                \(history)
            """)
    }

    private func check(_ condition: Bool, _ what: @autoclosure () -> String) throws {
        if !condition { throw violation(what()) }
    }

    private func log(_ entry: SoakLogEntry) {
        if recent.count == 16 { recent.removeFirst() }
        recent.append(entry)
    }

    // MARK: Scheduler

    private func schedule(at time: TimeInterval, _ action: SoakAction) {
        order += 1
        timers.append(SoakTimer(time: time, order: order, action: action))
    }

    private func soon(_ action: SoakAction) {
        schedule(at: now, action)
    }

    private func advance(to time: TimeInterval) throws {
        while let index = nextTimer(notAfter: time) {
            let timer = timers.remove(at: index)
            now = max(now, timer.time)
            try perform(timer.action)
        }
        now = time
    }

    private func settle() throws {
        try advance(to: now)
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

    private func perform(_ action: SoakAction) throws {
        switch action {
        case .client(let event):
            try clientEvent(event)
        case .gateway(let event):
            try gatewayEvent(event)
        case .connectDone(let linkGeneration):
            try connectDone(linkGeneration)
        case .authDone(let linkGeneration):
            try authDone(linkGeneration)
        case .deliver(let linkGeneration, let toGateway, let bytes):
            guard generation == linkGeneration, link == .up, silentGeneration != linkGeneration else { return }
            let message: ControlMessage
            do {
                message = try ControlCodec.decode(bytes)
            } catch {
                throw violation("a control message did not decode: \(error)")
            }
            stats.messages += 1
            if toGateway {
                try gatewayEvent(.received(message))
            } else {
                try clientEvent(.received(message))
            }
        case .linkClose(let linkGeneration, let byGateway):
            try linkClose(linkGeneration, byGateway: byGateway)
        case .setupDone(let kind, let id):
            try setupDone(kind, id: id)
        case .reading:
            try reading()
            schedule(at: now + 1, .reading)
        case .gatewaySample:
            try gatewaySample()
            schedule(at: now + 1, .gatewaySample)
        }
    }

    // MARK: Mac side

    private func clientEvent(_ event: SessionEvent) throws {
        log(.client(now, event))
        let before = SoakClientSnapshot(machine)
        let effects = coordinator.handle(event, now: now)
        try afterClient(.event(event), effects, before, fromTick: event == .tick, policy: false)
        try carryClient(effects)
    }

    private func afterClient(_ cause: SoakCause, _ effects: [SessionEffect], _ before: SoakClientSnapshot,
                             fromTick: Bool, policy: Bool) throws {
        let machine = self.machine
        let negotiating = machine.peerMessagesAccepted
        if before.negotiating || negotiating { lastNegotiatingAt = now }
        if machine.controlUp && !before.controlUp { macControlUpAt = now }
        if machine.authorized && !before.authorized {
            capabilitiesSinceAuthentication = false
            recoveryConnects = 0
            lastAuthenticatedAt = now
        }
        if before.negotiating, case .event(.received(.capabilities)) = cause {
            capabilitiesSinceAuthentication = true
        }
        if case .event(.userConnect) = cause, before.target == nil, machine.target != nil {
            recoveryConnects = 0
            dataRetryProposals = 0
            setupFallbacks = 0
        }
        switch cause {
        case .event(.userSelectMode):
            if before.mode != machine.mode {
                dataRetryProposals = 0
                setupFallbacks = 0
            }
        case .event(.dataReady(let kind)):
            if before.candidate == kind && machine.active == kind {
                dataRetryProposals = 0
                setupFallbacks = 0
            }
        default:
            break
        }
        // D1.5: a missed setup deadline ends only on a tick, and closes the candidate it ended.
        let expired = machine.dataSetupTimeouts - before.setupTimeouts
        if expired > 0 {
            stats.setupTimeouts += expired
            try check(fromTick && expired == 1, "\(expired) setup deadlines missed on \(cause)")
            try check(before.candidate != nil && machine.candidate != before.candidate,
                      "a missed setup deadline left candidate \(String(describing: machine.candidate)) after \(cause)")
            if let kind = before.candidate {
                try check(effects.contains(.closeData(kind)), "a missed setup deadline did not close \(kind)")
            }
        }
        // D1.6: a missed authentication deadline ends only on a tick and drops the link it ended;
        // an unanswered proposal ends only on a tick and is no longer pending.
        let unauthenticated = machine.authenticationTimeouts - before.authenticationTimeouts
        if unauthenticated > 0 {
            stats.authenticationTimeouts += unauthenticated
            try check(fromTick && unauthenticated == 1 && before.controlUp && !before.authorized,
                      "\(unauthenticated) authentication deadlines missed on \(cause)")
            try check(!machine.controlUp && effects.contains(.disconnectControl),
                      "a missed authentication deadline left control up after \(cause)")
        }
        // D1.6: a missed connection deadline ends only on a tick and stops the attempt it ended.
        let unconnected = machine.connectTimeouts - before.connectTimeouts
        if unconnected > 0 {
            stats.connectTimeouts += unconnected
            try check(fromTick && unconnected == 1 && before.controlConnecting,
                      "\(unconnected) connection deadlines missed on \(cause)")
            try check(!machine.controlConnecting && effects.contains(.disconnectControl),
                      "a missed connection deadline left the attempt open after \(cause)")
        }
        let unanswered = machine.proposalTimeouts - before.proposalTimeouts
        if unanswered > 0 {
            stats.proposalTimeouts += unanswered
            try check(fromTick && unanswered == 1 && before.pending != nil,
                      "\(unanswered) proposals unanswered on \(cause)")
            try check(machine.pendingProposal?.id != before.pending?.id,
                      "an unanswered proposal \(String(describing: before.pending)) is still pending after \(cause)")
        }

        // No data path is negotiated or opened without authenticated BLE control.
        try check(machine.candidate == nil || negotiating,
                  "candidate \(String(describing: machine.candidate)) without authenticated control after \(cause)")
        try check(machine.pendingProposal == nil || negotiating, "proposal pending without authenticated control after \(cause)")
        // Live data without control only inside the bounded grace window.
        if let active = machine.active, !negotiating {
            try check(now <= lastNegotiatingAt + soakGrace + soakEpsilon,
                      "\(active) still active \(now - lastNegotiatingAt) s after authenticated control ended (grace \(soakGrace) s) after \(cause)")
        }

        if case .event(.received(.modeDecision(let decision))) = cause, !decision.accepted,
           before.pending?.id == decision.proposalID {
            stats.rejections += 1
        }
        let proposed = proposals(effects)
        try check(proposed.count <= 1, "\(proposed.count) proposals from one event \(cause)")
        for proposal in proposed {
            stats.proposals += 1
            try check(proposal.mode == machine.mode, "proposal for \(proposal.mode) while in \(machine.mode)")
            try check(machine.mode.allowedTransports.contains(proposal.transport),
                      "proposed \(proposal.transport), which \(machine.mode) does not allow")
            try check(machine.pendingProposal == proposal, "proposal \(proposal) is not the pending one after \(cause)")
            try check(machine.candidate == nil,
                      "proposed \(proposal.transport) while candidate \(String(describing: machine.candidate)) is being established after \(cause)")
            if let pending = before.pending {
                let replaces: Bool
                switch cause {
                case .event(.userSelectMode):
                    replaces = before.mode != machine.mode
                case .event(.received(.modeDecision(let decision))):
                    replaces = decision.proposalID == pending.id
                case .event(.tick):
                    replaces = unanswered > 0  // D1.6: dropped as unanswered first
                default:
                    replaces = false
                }
                try check(replaces, "proposed \(proposal.transport) while proposal \(pending) was still pending, on \(cause)")
            }
            proposalSentAt = now
            if fromTick && (expired > 0 || unanswered > 0) {
                // A fallback after a missed setup or answer deadline, like one after a reported
                // setup failure or a rejection: each takes one transport out of the mode, so they
                // are bounded by the retries.
                setupFallbacks += 1
                try check(setupFallbacks <= (SessionConfiguration().dataRetryAttempts + 1) * TransportKind.allCases.count,
                          "\(setupFallbacks) setup-deadline fallbacks since the last success or user action")
            } else if fromTick {
                dataRetryProposals += 1
                try check(dataRetryProposals <= SessionConfiguration().dataRetryAttempts,
                          "\(dataRetryProposals) data retries since the last success or user action")
            }
            if policy {
                if proposal.transport == .bluetooth {
                    stats.policyDemotions += 1
                    try check(now - lastPeerWiFiActivation >= 30 - soakEpsilon,
                              "demotion \(now - lastPeerWiFiActivation) s after peer Wi-Fi became active")
                    try check(now - lastBusySampleAt >= 60 - soakEpsilon,
                              "demotion \(now - lastBusySampleAt) s after the last sample that was not low")
                } else {
                    stats.policyPromotions += 1
                }
                try check(machine.mode == .auto && before.active != nil && proposal.transport != before.active,
                          "demand proposed \(proposal.transport) outside Auto or without an active path")
            }
        }
        for effect in effects {
            switch effect {
            case .openData(let kind):
                try check(machine.mode.allowedTransports.contains(kind), "opened \(kind), which \(machine.mode) does not allow")
                try check(machine.candidate == kind, "opened \(kind), which is not the agreed candidate")
                // P2.2: the one wake the machine holds is at or before the new setup deadline.
                try check(machine.scheduledWake.map { $0 <= now + deadlines.seconds(for: kind) + soakEpsilon } == true,
                          "opened \(kind) without a wake at or before its setup deadline")
                candidateOpenedAt = now
            case .connectControl:
                // D1.6: every attempt starts with a wake at or before its connection deadline.
                try check(machine.scheduledWake.map { $0 <= now + controlDeadlines.connectSeconds + soakEpsilon } == true,
                          "started a control connection attempt without a wake at or before its deadline")
                macConnectStartedAt = now
                if fromTick {
                    recoveryConnects += 1
                    try check(recoveryConnects <= SessionConfiguration().controlRecoveryAttempts,
                              "\(recoveryConnects) control recovery attempts since control was last authenticated")
                }
            default:
                break
            }
        }

        // Make before break: a working path closes only once its replacement is ready, unless
        // it failed itself or nothing replaces it.
        if let previous = before.active, effects.contains(.closeData(previous)) {
            let failed: Bool
            switch cause {
            case .event(.dataFailed(let kind)): failed = kind == previous
            case .event(.usbAttachment(false)): failed = previous == .usb
            default: failed = false
            }
            try check(machine.active != previous, "closed \(previous) but it is still active")
            if fromTick && machine.active == nil { stats.graceCloses += 1 }
            if !failed && machine.active != nil { stats.switches += 1 }
            if !failed {
                try check(machine.active != nil || (machine.pendingProposal == nil && machine.candidate == nil),
                          "closed working \(previous) before its replacement was ready on \(cause)")
            }
        }

        // Manual modes and USB: a path the mode does not allow stays only while its
        // replacement is negotiated, or while control is down (bounded above).
        if let active = machine.active, !machine.mode.allowedTransports.contains(active) {
            try check(machine.pendingProposal != nil || machine.candidate != nil || !negotiating
                        || !capabilitiesSinceAuthentication,
                      "\(active) active in \(machine.mode) with no replacement being negotiated after \(cause)")
        }

        // Status never claims Internet without a data path and gateway cellular.
        let status = machine.status
        if status.hasInternet {
            try check(machine.active != nil, "status \(status) claims Internet with no data path")
            try check(machine.cellularAvailable == true, "status \(status) claims Internet without gateway cellular")
        }
        if case .online(let kind) = status {
            try check(kind == machine.active && negotiating, "status \(status) without authenticated control")
        }
        if case .controlRecovering(let flowing, _) = status {
            try check(flowing == nil || flowing == machine.active, "status \(status) while \(String(describing: machine.active)) is active")
        }

        if machine.active != previousActive {
            if machine.active == .peerWiFi { lastPeerWiFiActivation = now }
            if let active = machine.active, let last = lastNonNilActive, active != last {
                transitionTimes.append(now)
                if transitionTimes.count > 3 { transitionTimes.removeFirst() }
                stats.transitions += 1
            }
            if let active = machine.active { lastNonNilActive = active }
            previousActive = machine.active
        }
    }

    private func carryClient(_ effects: [SessionEffect]) throws {
        for effect in effects {
            switch effect {
            case .connectControl:
                endLink(notifyClient: false)
                generation += 1
                link = .connecting
                closing = false
                // Only drawn when unanswered connections are enabled, so the default soak's sequence is unchanged.
                if unansweredConnections && rng.chance(25) {
                    stats.unansweredConnections += 1
                    log(.world(now, "no gateway answers the connection attempt"))
                    break
                }
                schedule(at: now + connectDelay, .connectDone(generation))
            case .authenticate:
                guard link == .up && !closing else { break }
                // Only drawn when silent handshakes are enabled, so the default soak's sequence is unchanged.
                if silentHandshakes && rng.chance(25) {
                    stats.silentHandshakes += 1
                    log(.world(now, "the iPhone never answers the handshake"))
                    break
                }
                let delay = authDelay + (slowAuth ? 20 + 25 * rng.unit() : 0)
                schedule(at: now + delay, .authDone(generation))
            case .send(let message):
                if link == .up && !closing { try send(message, toGateway: true) }
            case .openData(let kind):
                try check(links[kind] == nil, "opened \(kind) again while it is already open or opening")
                linkIDs += 1
                links[kind] = SoakDataLink(up: false, id: linkIDs)
                let base: TimeInterval
                let span: TimeInterval
                switch kind {
                case .bluetooth: base = 0.3; span = 0.7
                case .peerWiFi: base = 0.4; span = 2.0
                case .usb: base = 0.2; span = 0.3
                }
                schedule(at: now + base + span * rng.unit(), .setupDone(kind, linkIDs))
            case .closeData(let kind):
                if let removed = links.removeValue(forKey: kind), removed.up {
                    soon(.gateway(.dataLinkClosed(kind)))
                }
            case .disconnectControl:
                if link != .down {
                    closing = true
                    schedule(at: max(now, tailToGateway), .linkClose(generation: generation, byGateway: false))
                }
            case .wake(let time):
                schedule(at: time, .client(.tick))
            }
        }
    }

    private func send(_ message: ControlMessage, toGateway: Bool) throws {
        let bytes: Data
        do {
            bytes = try ControlCodec.encode(message)
        } catch {
            throw violation("\(message) did not encode: \(error)")
        }
        // Only drawn when lost decisions are enabled, so the default soak's sequence is unchanged.
        if lostDecisions && !toGateway, case .modeDecision = message, rng.chance(20) {
            stats.lostDecisions += 1
            log(.world(now, "a mode decision is lost"))
            return
        }
        let time: TimeInterval
        if toGateway {
            tailToGateway = max(tailToGateway, now + latency)
            time = tailToGateway
        } else {
            tailToClient = max(tailToClient, now + latency)
            time = tailToClient
        }
        schedule(at: time, .deliver(generation: generation, toGateway: toGateway, bytes: bytes))
    }

    // MARK: Control link

    /// Ends the current control link at once, as a radio loss or a new connection does.
    private func endLink(notifyClient: Bool) {
        guard link != .down else { return }
        link = .down
        closing = false
        if gatewaySeesLink {
            gatewaySeesLink = false
            soon(.gateway(.controlLost))
        }
        if notifyClient { soon(.client(.controlLost)) }
    }

    private func connectDone(_ linkGeneration: Int) throws {
        guard linkGeneration == generation, link == .connecting else { return }
        guard bleOn && inRange && gateway.running else {
            link = .down
            try clientEvent(.controlLost)
            return
        }
        link = .up
        gatewaySeesLink = true
        try gatewayEvent(.controlConnected)
        if link == .up && generation == linkGeneration {
            try clientEvent(.controlConnected(soakPhone))
        }
    }

    private func authDone(_ linkGeneration: Int) throws {
        guard linkGeneration == generation, link == .up, !closing else { return }
        if gatewayPaired {
            try gatewayEvent(.clientAuthenticated(soakMac))
            if generation == linkGeneration && link == .up {
                try clientEvent(.peerAuthenticated(soakPhone))
            }
        } else {
            try clientEvent(.peerAuthenticationFailed(soakPhone))
        }
    }

    private func linkClose(_ linkGeneration: Int, byGateway: Bool) throws {
        guard linkGeneration == generation, link != .down else { return }
        link = .down
        closing = false
        if byGateway {
            try clientEvent(.controlLost)
        } else if gatewaySeesLink {
            gatewaySeesLink = false
            try gatewayEvent(.controlLost)
        }
    }

    // MARK: Data links

    private func usable(_ kind: TransportKind) -> Bool {
        switch kind {
        case .peerWiFi: return wifiWorks
        case .usb: return cable
        case .bluetooth: return bleOn && inRange
        }
    }

    private func setupDone(_ kind: TransportKind, id: Int) throws {
        guard let entry = links[kind], entry.id == id else { return }
        // Only drawn when stalled setups are enabled, so the default soak's sequence is unchanged.
        if stalledSetups && rng.chance(30) {
            links[kind]?.stalled = true
            stats.stalledSetups += 1
            if gateway.armed == kind && rng.chance(50) {
                // The iPhone's dialer gave up: it releases its arm and tells the Mac nothing.
                log(.world(now, "the iPhone gives up on \(kind)"))
                soon(.gateway(.dataLinkClosed(kind)))
            } else {
                log(.world(now, "\(kind) setup stalls"))
            }
            return
        }
        if !usable(kind) || rng.chance(setupFailPercent) {
            links.removeValue(forKey: kind)
            try clientEvent(.dataFailed(kind))
            return
        }
        links[kind] = SoakDataLink(up: true, id: id)
        if rng.chance(50) {
            soon(.client(.dataReady(kind)))
            soon(.gateway(.dataLinkBound(kind)))
        } else {
            soon(.gateway(.dataLinkBound(kind)))
            soon(.client(.dataReady(kind)))
        }
    }

    /// A data link drops under both ends.
    private func dropLink(_ kind: TransportKind) {
        guard let entry = links.removeValue(forKey: kind) else { return }
        soon(.client(.dataFailed(kind)))
        if entry.up { soon(.gateway(.dataLinkClosed(kind))) }
    }

    // MARK: iPhone side

    private func gatewayEvent(_ event: GatewayEvent) throws {
        log(.gateway(now, event))
        let preAccepting = gateway.running && gateway.controlUp && gatewayAuthenticated && gateway.client != nil
        let preArmed = gateway.armed
        let preTimeouts = gateway.dataSetupTimeouts
        let preAuthenticated = gateway.controlUp && gatewayAuthenticated
        let preControlUp = gateway.controlUp
        let preAuthenticationTimeouts = gateway.authenticationTimeouts
        let effects = gateway.handle(event, now: now)
        if gateway.controlUp && (!preControlUp || event == .controlConnected) { gatewayControlUpAt = now }
        let droppedUnauthenticated = gateway.authenticationTimeouts - preAuthenticationTimeouts
        if droppedUnauthenticated > 0 {
            stats.gatewayAuthenticationTimeouts += droppedUnauthenticated
            try check(event == .tick && droppedUnauthenticated == 1 && preControlUp && !preAuthenticated
                        && !gateway.controlUp && effects.contains(.disconnectControl),
                      "the iPhone missed \(droppedUnauthenticated) authentication deadlines on \(event)")
        }

        let sentCapabilities = effects.contains { effect in
            if case .send(.capabilities) = effect { return true }
            return false
        }
        if case .clientAuthenticated = event, sentCapabilities {
            gatewayAuthenticated = true
        } else if event == .controlConnected || event == .controlLost || event == .userStop {
            gatewayAuthenticated = false
        } else {
            gatewayAuthenticated = gatewayAuthenticated && gateway.controlUp && gateway.client != nil && gateway.running
        }
        if preAccepting, case .received(.settings(let settings)) = event {
            gatewayKnownMode = settings.mode
        }
        let armed = effects.compactMap { effect -> TransportKind? in
            if case .armData(let kind) = effect { return kind }
            return nil
        }
        let disarmedByDeadline = gateway.dataSetupTimeouts - preTimeouts
        if disarmedByDeadline > 0 {
            stats.gatewaySetupTimeouts += disarmedByDeadline
            try check(event == .tick && disarmedByDeadline == 1 && preArmed != nil && gateway.armed == nil,
                      "the iPhone missed \(disarmedByDeadline) setup deadlines on \(event)")
        }
        if !armed.isEmpty {
            gatewayArmedAt = now
            try check(gateway.scheduledWake.map { $0 <= now + deadlines.seconds(for: armed[0]) + soakEpsilon } == true,
                      "the iPhone armed \(armed) without a wake at or before its setup deadline")
            guard case .received(.proposeMode(let proposal)) = event else {
                throw violation("the iPhone armed \(armed) on \(event)")
            }
            try check(armed == [proposal.transport], "the iPhone armed \(armed) for a proposal of \(proposal.transport)")
            try check(effects.contains(.send(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true)))),
                      "the iPhone armed \(armed) without accepting proposal \(proposal.id)")
            try check(proposal.mode.allowedTransports.contains(proposal.transport),
                      "the iPhone armed \(proposal.transport) for mode \(proposal.mode)")
            gatewayKnownMode = proposal.mode
        }

        let authenticated = gateway.controlUp && gatewayAuthenticated
        if preAuthenticated || authenticated { gatewayLastAuthenticatedAt = now }
        if !gateway.running {
            try check(gateway.armed == nil && gateway.active == nil && !gateway.controlUp,
                      "the stopped iPhone holds data or control after \(event)")
        }
        if let armedKind = gateway.armed {
            try check(gateway.running && gateway.controlUp && gatewayAuthenticated && gateway.client != nil,
                      "the iPhone armed \(armedKind) without an authenticated client after \(event)")
            try check(now - gatewayArmedAt <= deadlines.seconds(for: armedKind) + soakEpsilon,
                      "the iPhone has held \(armedKind) armed \(now - gatewayArmedAt) s, past its setup deadline")
            try check(gatewayKnownMode.map { $0.allowedTransports.contains(armedKind) } == true,
                      "the iPhone armed \(armedKind) while the Mac's mode is \(String(describing: gatewayKnownMode)) after \(event)")
        }
        if let active = gateway.active {
            try check(gateway.running && gateway.client != nil, "the iPhone serves \(active) without a client")
            if !authenticated {
                try check(now <= gatewayLastAuthenticatedAt + soakGrace + soakEpsilon,
                          "the iPhone still serves \(active) \(now - gatewayLastAuthenticatedAt) s after authenticated control ended")
            }
        }
        if case .dataLinkBound(let kind) = event, gateway.active == kind {
            try check(preArmed == kind, "the iPhone bound \(kind), which it had not armed")
        }
        try carryGateway(effects)
    }

    private func carryGateway(_ effects: [GatewayEffect]) throws {
        for effect in effects {
            switch effect {
            case .send(let message):
                if link == .up && gatewaySeesLink && !closing { try send(message, toGateway: false) }
            case .closeData(let kind):
                // A link that never completed on the Mac: the iPhone stopping its side tells the
                // Mac nothing, so only the Mac's own deadline or its own decisions end it.
                if links[kind]?.stalled == true { break }
                if links.removeValue(forKey: kind) != nil { soon(.client(.dataFailed(kind))) }
            case .disconnectControl:
                if link != .down && gatewaySeesLink {
                    gatewaySeesLink = false
                    closing = true
                    schedule(at: max(now, tailToClient), .linkClose(generation: generation, byGateway: true))
                }
            case .wake(let time):
                schedule(at: time, .gateway(.tick))
            case .startAdvertising, .stopAdvertising, .armData:
                break
            }
        }
    }

    // MARK: Demand

    private func load() -> SoakLoad {
        switch profile {
        case .idle:
            return SoakLoad(up: 0, down: 0, queued: 0, age: 0, internet: 0, gatewayQueued: 0, gatewayAge: 0)
        case .light:
            return SoakLoad(up: 500, down: 1_500, queued: 0, age: 0, internet: 1_500, gatewayQueued: 0, gatewayAge: 0)
        case .heavy:
            return SoakLoad(up: 5_000, down: 75_000, queued: 0, age: 0, internet: 75_000, gatewayQueued: 20_000, gatewayAge: 0.2)
        case .backlog:
            return SoakLoad(up: 1_000, down: 1_000, queued: 100_000, age: 0.8, internet: 1_000, gatewayQueued: 0, gatewayAge: 0)
        case .bursty:
            if Int(now) % 4 < 2 {
                return SoakLoad(up: 5_000, down: 60_000, queued: 0, age: 0, internet: 60_000, gatewayQueued: 0, gatewayAge: 0)
            }
            return SoakLoad(up: 300, down: 700, queued: 0, age: 0, internet: 700, gatewayQueued: 0, gatewayAge: 0)
        case .gatewayDownload:
            // The Mac sees little; the gateway sees the download and its queue.
            return SoakLoad(up: 500, down: 4_000, queued: 0, age: 0, internet: 60_000, gatewayQueued: 30_000, gatewayAge: 0.3)
        }
    }

    private func reading() throws {
        log(.reading(now))
        let current = load()
        bytesFromApps += current.up
        bytesForApps += current.down
        let before = SoakClientSnapshot(machine)
        let step = coordinator.record(DemandReading(time: now, bytesFromApps: bytesFromApps, bytesForApps: bytesForApps,
                                                    queuedBytes: current.queued, oldestQueuedAge: current.age),
                                      bluetoothDataHealthy: bleOn && inRange)
        if let sample = step.measurement?.sample, sample.offeredBytesPerSecond >= 10_000 || sample.queuedBytes != 0 {
            lastBusySampleAt = sample.time
        }
        try afterClient(.reading, step.effects, before, fromTick: false, policy: true)
        try carryClient(step.effects)
    }

    private func gatewaySample() throws {
        let current = load()
        bytesFromInternet += current.internet
        try gatewayEvent(.demandSampled(GatewayDemandReading(time: now, bytesFromInternet: bytesFromInternet,
                                                             queuedBytes: current.gatewayQueued,
                                                             oldestQueuedAge: current.gatewayAge)))
    }

    // MARK: Cross-end checks

    private func crossChecks() throws {
        let machine = self.machine
        let upLinks = Set(links.filter { $0.value.up }.map(\.key))
        let openingLinks = Set(links.filter { !$0.value.up }.map(\.key))
        let macActive: Set<TransportKind> = machine.active.map { [$0] } ?? []
        let phoneActive: Set<TransportKind> = gateway.active.map { [$0] } ?? []
        try check(upLinks == macActive && macActive == phoneActive,
                  "data links up \(upLinks), Mac active \(String(describing: machine.active)), iPhone active \(String(describing: gateway.active))")
        let macCandidate: Set<TransportKind> = machine.candidate.map { [$0] } ?? []
        try check(openingLinks == macCandidate,
                  "data links opening \(openingLinks), Mac candidate \(String(describing: machine.candidate))")
        // D1.5: nothing waits for a data path beyond its setup deadline, on either end.
        if let kind = machine.candidate {
            try check(now - candidateOpenedAt <= deadlines.seconds(for: kind) + soakEpsilon,
                      "the Mac has waited \(now - candidateOpenedAt) s for \(kind), past its setup deadline")
        }
        if let kind = gateway.armed {
            try check(now - gatewayArmedAt <= deadlines.seconds(for: kind) + soakEpsilon,
                      "the iPhone has held \(kind) armed \(now - gatewayArmedAt) s, past its setup deadline")
        }
        // P2.2: each end holds one coalesced wake, and a tick is scheduled at or before its
        // earliest deadline, so no deadline can be missed for want of a wake.
        if let deadline = machine.nextDeadline {
            try check(machine.scheduledWake == deadline, "the Mac's wake \(String(describing: machine.scheduledWake)) is not its next deadline \(deadline)")
            try check(timers.contains { timer in
                if case .client(.tick) = timer.action { return timer.time <= deadline + soakEpsilon }
                return false
            }, "no Mac tick is scheduled by its next deadline \(deadline)")
        }
        if let deadline = gateway.nextDeadline {
            try check(gateway.scheduledWake == deadline, "the iPhone's wake \(String(describing: gateway.scheduledWake)) is not its next deadline \(deadline)")
            try check(timers.contains { timer in
                if case .gateway(.tick) = timer.action { return timer.time <= deadline + soakEpsilon }
                return false
            }, "no iPhone tick is scheduled by its next deadline \(deadline)")
        }
        // D1.6: nothing waits on the peer over BLE control beyond its deadline, on either end,
        // and no connection attempt (a scan for a gateway) outlives its connection deadline.
        if machine.controlConnecting {
            try check(now - macConnectStartedAt <= controlDeadlines.connectSeconds + soakEpsilon,
                      "the Mac has tried to connect for \(now - macConnectStartedAt) s, past its connection deadline")
        }
        if machine.target != nil, machine.controlUp, !machine.authorized {
            try check(now - macControlUpAt <= controlDeadlines.authenticationSeconds + soakEpsilon,
                      "the Mac has waited \(now - macControlUpAt) s for the iPhone to authenticate, past its deadline")
        }
        if let pending = machine.pendingProposal {
            try check(now - proposalSentAt <= controlDeadlines.proposalAnswerSeconds + soakEpsilon,
                      "proposal \(pending) has waited \(now - proposalSentAt) s for an answer, past its deadline")
        }
        if gateway.running, gateway.controlUp, !gatewayAuthenticated {
            try check(now - gatewayControlUpAt <= controlDeadlines.authenticationSeconds + soakEpsilon,
                      "the iPhone has waited \(now - gatewayControlUpAt) s for the Mac to authenticate, past its deadline")
        }
        let status = machine.status
        if case .online(let kind) = status {
            stats.onlineSteps += 1
            if kind == .usb { stats.usbOnlineSteps += 1 }
        }
        if case .controlRecovering(let flowing, _) = status, flowing != nil {
            stats.recoveringWithDataSteps += 1
        }
        var remaining: [TimeInterval] = []
        for deadline in disconnectDeadlines {
            guard now + soakEpsilon >= deadline else {
                remaining.append(deadline)
                continue
            }
            if machine.target == nil {
                try check(gateway.armed == nil && gateway.active == nil && !gatewayAuthenticated,
                          "the iPhone still armed \(String(describing: gateway.armed)), active \(String(describing: gateway.active)) or authenticated after the Mac disconnected")
            }
        }
        disconnectDeadlines = remaining
        // W2.3: with a heartbeat, a silent control link is declared lost within its bound.
        if let interval = recovery.heartbeat?.seconds, silentGeneration == generation, link == .up,
           machine.peerMessagesAccepted {
            let quietSince = max(silentSince, lastAuthenticatedAt)
            let bound = Double(ControlHeartbeat.defaultMissBudget + 1) * interval
            try check(now - quietSince <= bound + soakEpsilon,
                      "control still accepted \(now - quietSince) s into a silent link (heartbeat bound \(bound) s)")
        }
        if family == .demand {
            let lastMinute = transitionTimes.filter { $0 > now - 60 }
            try check(lastMinute.count <= 2, "\(lastMinute.count) transitions within 60 s under demand alone: \(lastMinute)")
        }
    }

    private func checkAfterStep(_ what: String) throws {
        let machine = self.machine
        if what == "disconnect" && machine.target == nil {
            try check(machine.active == nil && machine.candidate == nil && machine.pendingProposal == nil
                        && !machine.controlUp && !machine.controlConnecting && links.isEmpty && gateway.active == nil,
                      "something is still open after the user disconnected")
            disconnectDeadlines.append(now + latency)
        }
        // A stalled setup (opt-in fault) is the Mac's listener still waiting: the iPhone's close
        // cannot reach it, so it ends when the Mac hears of the loss or at its setup deadline,
        // which `crossChecks` bounds. Every other link must be gone at once.
        let completedOrFailing = links.filter { !$0.value.stalled }
        if what == "revoke" && !gatewayPaired {
            try check(completedOrFailing.isEmpty && machine.active == nil && gateway.active == nil && gateway.armed == nil,
                      "data is still open after the iPhone revoked the Mac")
        }
        if what == "gatewayStop" && !gateway.running {
            try check(completedOrFailing.isEmpty && machine.active == nil, "data is still open after the gateway stopped")
        }
    }

    // MARK: Generator

    /// One external event: user, environment or demand. Returns its name for step checks.
    private func external() throws -> String {
        if family == .demand {
            if rng.chance(30) { profile = rng.pick(SoakProfile.allCases) }
            return "demand"
        }
        // Only drawn when silent links are enabled, so the default soak's sequence is unchanged.
        if silentGeneration == generation && rng.chance(5) {
            silentGeneration = nil
            log(.world(now, "control link carries messages again"))
            return "speak"
        }
        // The environment and the user tend to put things right again.
        if !bleOn && rng.chance(25) {
            bleOn = true
            log(.world(now, "Bluetooth on"))
            try clientEvent(.bluetoothChanged(.poweredOn))
            return "bleOn"
        }
        if !inRange && rng.chance(25) {
            inRange = true
            log(.world(now, "back in range"))
            return "inRange"
        }
        if !gateway.running && rng.chance(25) {
            soon(.gateway(.userStart))
            return "gatewayStart"
        }
        if !gatewayPaired && rng.chance(20) {
            gatewayPaired = true
            soon(.gateway(.clientPaired(soakMac)))
            return "repair"
        }
        if !wifiWorks && rng.chance(15) {
            wifiWorks = true
            log(.world(now, "peer Wi-Fi works"))
            return "wifiOn"
        }
        if !gateway.cellularAvailable && rng.chance(20) {
            soon(.gateway(.cellularChanged(true)))
            return "cellularOn"
        }
        let status = machine.status
        let stuck: Bool
        switch status {
        case .stopped, .authenticationRequired, .offline(.controlLost), .offline(.gatewayStopped): stuck = true
        default: stuck = false
        }
        if stuck && rng.chance(20) {
            if machine.target != nil { soon(.client(.userDisconnect)) }
            soon(.client(.userConnect(soakPhone)))
            disconnectDeadlines = []
            return "reconnect"
        }
        let roll = rng.below(1000)
        switch roll {
        case ..<200:
            profile = rng.pick(SoakProfile.allCases)
            return "profile"
        case ..<260:
            soon(.client(.userSelectMode(rng.pick(soakModes))))
            return "mode"
        case ..<272:
            soon(.client(.userDisconnect))
            return "disconnect"
        case ..<285:
            if bleOn {
                bleOn = false
                let availability: BluetoothAvailability = rng.pick([.poweredOff, .poweredOff, .unauthorized])
                try clientEvent(.bluetoothChanged(availability))
                endLink(notifyClient: false)
                if links[.bluetooth] != nil { dropLink(.bluetooth) }
            }
            return "bleOff"
        case ..<335:
            log(.world(now, "control lost"))
            endLink(notifyClient: true)
            return "controlLoss"
        case ..<350:
            if inRange {
                inRange = false
                log(.world(now, "out of range"))
                endLink(notifyClient: true)
                if links[.bluetooth] != nil { dropLink(.bluetooth) }
            }
            return "outOfRange"
        case ..<400:
            if cable {
                cable = false
                links.removeValue(forKey: .usb)
                soon(.client(.usbAttachment(false)))
                if gatewaySeesCable {
                    gatewaySeesCable = false
                    soon(.gateway(.usbAttachment(false)))
                }
            } else {
                cable = true
                if rng.chance(85) {
                    gatewaySeesCable = true
                    soon(.gateway(.usbAttachment(true)))
                }
                soon(.client(.usbAttachment(true)))
            }
            return "cable"
        case ..<415:
            if gateway.cellularAvailable { soon(.gateway(.cellularChanged(false))) }
            return "cellularOff"
        case ..<435:
            if wifiWorks {
                wifiWorks = false
                log(.world(now, "peer Wi-Fi stops working"))
                if links[.peerWiFi]?.up == true { dropLink(.peerWiFi) }
            }
            return "wifiOff"
        case ..<485:
            let up = links.filter { $0.value.up }.map(\.key).sorted { $0.rawValue < $1.rawValue }
            if !up.isEmpty {
                let kind = rng.pick(up)
                log(.world(now, "\(kind) link fails"))
                dropLink(kind)
            }
            return "linkFail"
        case ..<493:
            if gateway.running { soon(.gateway(.userStop)) }
            return "gatewayStop"
        case ..<499:
            if gatewayPaired {
                gatewayPaired = false
                soon(.gateway(.clientRevoked(soakMac)))
            }
            return "revoke"
        case ..<500:
            soon(.client(.peerRevoked(soakPhone)))
            return "clientRevoke"
        case ..<515:
            slowAuth.toggle()
            log(.world(now, slowAuth ? "authentication slow" : "authentication normal"))
            return "slowAuth"
        case ..<560 where silentLinks:
            if link == .up && silentGeneration != generation {
                silentGeneration = generation
                silentSince = now
                log(.world(now, "control link goes silent"))
            }
            return "silence"
        default:
            return "none"
        }
    }
}

// MARK: - Soak runs

final class SoakTests: XCTestCase {
    /// Runs `count` scenarios from consecutive seeds; reports at most a few violations.
    private func soak(_ family: SoakFamily, count: Int, steps: Int, firstSeed: UInt64,
                      stalledSetups: Bool = false, silentHandshakes: Bool = false,
                      lostDecisions: Bool = false, unansweredConnections: Bool = false) -> SoakStats {
        var total = SoakStats()
        var failures = 0
        for index in 0..<count {
            let world = SoakWorld(seed: firstSeed + UInt64(index), family: family, stalledSetups: stalledSetups,
                                  silentHandshakes: silentHandshakes, lostDecisions: lostDecisions,
                                  unansweredConnections: unansweredConnections)
            do {
                try world.run(steps: steps)
            } catch {
                failures += 1
                if failures <= 3 { XCTFail("\(error)") }
            }
            total.add(world.stats)
        }
        if failures > 3 { XCTFail("\(failures) of \(count) \(family.rawValue) scenarios failed; the first three are shown") }
        return total
    }

    /// 256 scenarios of 200 steps with every kind of fault and user action.
    func testFaultSoakKeepsEveryInvariant() {
        let stats = soak(.faults, count: 256, steps: 200, firstSeed: 0x70F5_0000)
        // The run must reach the states the invariants are about, or it proves nothing.
        XCTAssertGreaterThan(stats.messages, 20_000, "control messages crossed the codec")
        XCTAssertGreaterThan(stats.onlineSteps, 2_500)
        XCTAssertGreaterThan(stats.usbOnlineSteps, 200, "USB only was used")
        XCTAssertGreaterThan(stats.recoveringWithDataSteps, 300, "data flowed inside the grace window")
        XCTAssertGreaterThan(stats.graceCloses, 10, "the grace window closed live data")
        XCTAssertGreaterThan(stats.switches, 80, "make-before-break switches")
        XCTAssertGreaterThan(stats.rejections, 5, "the gateway rejected proposals")
        XCTAssertGreaterThan(stats.policyPromotions, 40, "demand promoted to peer Wi-Fi")
    }

    /// 48 scenarios of 200 steps in Auto with no faults: flapping demand alone never moves data
    /// more than twice a minute, and every demotion waits for 60 s of low demand.
    func testFlappingDemandSoakBoundsTransitions() {
        let stats = soak(.demand, count: 48, steps: 200, firstSeed: 0x70F5_D000)
        XCTAssertGreaterThan(stats.onlineSteps, 4_000)
        XCTAssertGreaterThan(stats.policyPromotions, 4)
        XCTAssertGreaterThan(stats.policyDemotions, 4)
    }

    /// D1.5: 128 scenarios of 200 steps with every fault, where 30% of data-link setups never
    /// complete. Half of those model the iPhone's peer Wi-Fi dialer giving up (it releases its arm
    /// and tells the Mac nothing, the gap found while wiring W2.3); the rest keep the iPhone armed.
    /// After every step no Mac candidate and no iPhone arm is older than its setup deadline, every
    /// other invariant still holds, and the session goes on: fallback, bounded retry, online again.
    func testStalledSetupsAreClearedWithinTheirDeadlines() {
        let stats = soak(.faults, count: 128, steps: 200, firstSeed: 0x70F5_5E70, stalledSetups: true)
        XCTAssertGreaterThan(stats.stalledSetups, 50, "setups stalled")
        XCTAssertGreaterThan(stats.setupTimeouts, 20, "the Mac's deadline cleared stalled candidates")
        XCTAssertGreaterThan(stats.gatewaySetupTimeouts, 5, "the iPhone's deadline cleared stale arms")
        XCTAssertGreaterThan(stats.onlineSteps, 500, "sessions came back online after stalls")
    }

    /// D1.6: 96 scenarios of 200 steps with every fault, where a quarter of BLE handshakes are
    /// never answered by the iPhone and a fifth of mode decisions never reach the Mac. After every
    /// step no control link on either end has been unauthenticated past its authentication
    /// deadline and no proposal has been pending past its answer deadline; every other invariant
    /// still holds, recovery stays within its budget, and sessions still come online.
    func testControlDeadlinesEndEveryWaitOnThePeer() {
        let stats = soak(.faults, count: 96, steps: 200, firstSeed: 0x70F5_C0DE,
                         silentHandshakes: true, lostDecisions: true)
        XCTAssertGreaterThan(stats.silentHandshakes, 20, "handshakes went unanswered")
        XCTAssertGreaterThan(stats.authenticationTimeouts, 20, "the Mac's deadline dropped silent links")
        XCTAssertGreaterThan(stats.gatewayAuthenticationTimeouts, 20, "the iPhone's deadline dropped silent links")
        XCTAssertGreaterThan(stats.lostDecisions, 20, "decisions were lost")
        XCTAssertGreaterThan(stats.proposalTimeouts, 20, "the Mac's deadline dropped unanswered proposals")
        XCTAssertGreaterThan(stats.onlineSteps, 500, "sessions came back online")
    }

    /// D1.6 connection deadline: 96 scenarios of 200 steps with every fault, where a quarter of BLE
    /// control connection attempts find no gateway and never complete (the iPhone is gone). After
    /// every step no attempt has been open past its connection deadline; each miss stops the
    /// attempt (`.disconnectControl`, which also ends the adapter's scan) on a tick and counts
    /// against the recovery budget, which the existing check bounds; every other invariant still
    /// holds and sessions still come online.
    func testConnectionDeadlineEndsEveryUnansweredAttempt() {
        let stats = soak(.faults, count: 96, steps: 200, firstSeed: 0x70F5_C044, unansweredConnections: true)
        XCTAssertGreaterThan(stats.unansweredConnections, 20, "connection attempts went unanswered")
        XCTAssertGreaterThan(stats.connectTimeouts, 10, "the Mac's deadline stopped unanswered attempts")
        XCTAssertGreaterThan(stats.onlineSteps, 250, "sessions came back online")
    }

    /// The default soak never leaves an attempt open long enough to miss its deadline.
    func testDefaultSoakMissesNoConnectionDeadline() {
        let stats = soak(.faults, count: 16, steps: 200, firstSeed: 0x70F5_0000)
        XCTAssertEqual(stats.connectTimeouts, 0)
        XCTAssertEqual(stats.unansweredConnections, 0)
    }

    /// Replays one scenario. Point it at a reported seed and step count while debugging.
    func testReplayOneScenario() {
        XCTAssertNoThrow(try replay(seed: 0x70F5_0000, family: .faults, steps: 200))
    }

    func replay(seed: UInt64, family: SoakFamily, steps: Int) throws {
        try SoakWorld(seed: seed, family: family).run(steps: steps)
    }
}

// MARK: - Regressions for defects the soak found (D1.4)

final class SoakRegressionTests: XCTestCase {
    private let mac = PeerID("mac-A")

    private func connectedGateway() -> GatewayMachine {
        var gateway = GatewayMachine(pairedClients: [mac], localTransports: everything)
        _ = gateway.handle(.userStart, now: 0)
        _ = gateway.handle(.controlConnected, now: 0)
        _ = gateway.handle(.clientAuthenticated(mac), now: 0)
        return gateway
    }

    /// Defect 1: a BLE control link that reconnected but never authenticated cleared the grace
    /// timer, so live data flowed without authenticated control for as long as authentication
    /// took, and a further drop restarted the window.
    func testReconnectingWithoutAuthenticationDoesNotExtendTheGraceWindow() {
        // An authentication deadline longer than the grace window, so this test sees the grace
        // window alone; ControlDeadlineTests covers the default deadline in the same sequence.
        var configuration = SessionConfiguration()
        configuration.controlDeadlines.authentication = 120
        var machine = makeMachine(configuration: configuration)
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.active, .peerWiFi)
        // P2.2: one wake per step, for the earliest deadline. The recovery attempt at 11 comes
        // first; once connected, the grace window's end at 40 is earlier than authentication's.
        XCTAssertEqual(machine.handle(.controlLost, now: 10), [.wake(at: 11)])
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 11), [.authenticate(phone), .wake(at: 40)])
        XCTAssertEqual(machine.status, .authenticating, "a connection alone is not a session")
        XCTAssertEqual(machine.handle(.controlLost, now: 12), [.wake(at: 13.5)])
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 13), [.authenticate(phone), .wake(at: 40)],
                       "the window runs from the first loss")
        XCTAssertEqual(machine.handle(.tick, now: 39.9), [])
        XCTAssertEqual(machine.handle(.tick, now: 40), [.closeData(.peerWiFi), .wake(at: 133)])
        XCTAssertNil(machine.active)
        XCTAssertFalse(machine.status.hasInternet)

        // Authentication ends the window: the session continues on a newly agreed path.
        let resumed = machine.handle(.peerAuthenticated(phone), now: 41)
        XCTAssertEqual(resumed.count, 2, "capabilities and settings")
        XCTAssertTrue(machine.peerMessagesAccepted)
        _ = machine.handle(.received(.capabilities(CapabilityAdvert(dataTransports: everything))), now: 41)
        machine.acceptPendingAndReady(now: 41.5)
        XCTAssertEqual(machine.status, .online(.peerWiFi))
        XCTAssertEqual(machine.handle(.tick, now: 100), [])
    }

    func testAuthenticationWithinTheGraceWindowKeepsTheLivePath() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.controlLost, now: 10)
        _ = machine.handle(.controlConnected(phone), now: 11)
        _ = machine.handle(.peerAuthenticated(phone), now: 20)
        XCTAssertEqual(machine.handle(.tick, now: 40), [], "re-authenticated in time")
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    /// Defect 2: the recovery budget reset on every BLE connection, so a link that connected
    /// and dropped before authenticating was retried without limit.
    func testRecoveryBudgetIsNotResetByAConnectionThatNeverAuthenticates() {
        var config = SessionConfiguration()
        config.controlRecoveryAttempts = 2
        config.controlLossGrace = 1000
        var machine = makeMachine(configuration: config)
        machine.establishControl()
        machine.acceptPendingAndReady()
        var effects = machine.handle(.controlLost, now: 0)
        var connects = 0
        for _ in 0..<10 {
            guard let wake = effects.compactMap({ effect -> TimeInterval? in
                if case .wake(let at) = effect, at < 1000 { return at }
                return nil
            }).min() else { break }
            effects = machine.handle(.tick, now: wake)
            if effects.contains(.connectControl(phone)) {
                connects += 1
                _ = machine.handle(.controlConnected(phone), now: wake)   // connects...
                effects = machine.handle(.controlLost, now: wake + 0.1)   // ...and drops before authenticating
            }
        }
        XCTAssertEqual(connects, 2)
        XCTAssertEqual(machine.status, .offline(.controlLost))
        XCTAssertNil(machine.active)
    }

    /// Defect 3: the gateway restarted its grace window on every control loss, so any central that
    /// connected and dropped (it need not authenticate) kept the old client's data link alive.
    func testGatewayGraceRunsFromTheFirstLoss() {
        var gateway = connectedGateway()
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi))), now: 1)
        _ = gateway.handle(.dataLinkBound(.peerWiFi), now: 1)
        XCTAssertEqual(gateway.handle(.controlLost, now: 5), [.wake(at: 35)])
        _ = gateway.handle(.controlConnected, now: 6)
        XCTAssertEqual(gateway.handle(.controlLost, now: 20), [.wake(at: 35)])
        XCTAssertEqual(gateway.handle(.tick, now: 35), [.closeData(.peerWiFi)])
        XCTAssertNil(gateway.active)
    }

    /// Defect 4: when the user left a mode and the replacement path failed or was rejected, the
    /// old path kept carrying data in a mode that does not allow it, indefinitely.
    func testDisallowedPathStopsWhenItsReplacementFails() {
        var machine = makeMachine(mode: .peerWiFiOnly)
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.active, .peerWiFi)
        let switched = machine.handle(.userSelectMode(.bluetoothOnly), now: 1)
        XCTAssertEqual(proposals(switched).map(\.transport), [.bluetooth])
        let proposal = machine.pendingProposal!
        XCTAssertEqual(machine.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 1),
                       [.openData(.bluetooth), .wake(at: 16)])
        XCTAssertEqual(machine.active, .peerWiFi, "make before break while BLE comes up")

        let failed = machine.handle(.dataFailed(.bluetooth), now: 2)
        XCTAssertTrue(failed.contains(.closeData(.peerWiFi)), "Bluetooth only never keeps peer Wi-Fi")
        XCTAssertNil(machine.active)
        XCTAssertEqual(machine.status, .offline(.dataPathFailed(.bluetooth)))
        XCTAssertTrue(failed.contains { if case .wake = $0 { return true }; return false }, "bounded retry, as with no path")
    }

    func testUSBStopsInAutoWhenEveryWirelessProposalIsRejected() {
        var machine = makeMachine(mode: .usbOnly)
        _ = machine.handle(.usbAttachment(true), now: 0)
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.active, .usb)
        _ = machine.handle(.userSelectMode(.auto), now: 1)
        let wifi = machine.pendingProposal!
        XCTAssertEqual(wifi.transport, .peerWiFi)
        let next = machine.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: false, reason: "no"))), now: 1)
        XCTAssertEqual(proposals(next).map(\.transport), [.bluetooth], "the next allowed transport is tried")
        XCTAssertEqual(machine.active, .usb, "still make before break")
        let bluetooth = machine.pendingProposal!
        let last = machine.handle(.received(.modeDecision(ModeDecision(proposalID: bluetooth.id, accepted: false, reason: "no"))), now: 1)
        XCTAssertEqual(last, [.closeData(.usb)], "Auto never keeps USB")
        XCTAssertEqual(machine.status, .offline(.peerRejectedMode("no")))
    }

    /// Defect 5: a hard failure of the active path, or a mode change, while a candidate was
    /// already coming up proposed again, so the same transport was opened twice.
    func testActiveFailureDuringAPromotionDoesNotProposeAgain() {
        var machine = makeMachine(mode: .bluetoothOnly)
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.userSelectMode(.auto), now: 1)
        XCTAssertEqual(proposals(machine.handle(.policyRecommends(.peerWiFi), now: 2)).map(\.transport), [.peerWiFi])
        let promotion = machine.pendingProposal!
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: promotion.id, accepted: true))), now: 2)
        XCTAssertEqual(machine.candidate, .peerWiFi)

        XCTAssertEqual(machine.handle(.dataFailed(.bluetooth), now: 3), [], "peer Wi-Fi is already coming up")
        XCTAssertNil(machine.pendingProposal)
        XCTAssertEqual(machine.status, .establishingData(.peerWiFi))
        XCTAssertEqual(machine.handle(.dataReady(.peerWiFi), now: 3.5), [])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    func testModeChangeKeepsAnAllowedCandidateWithoutProposingAgain() {
        var machine = makeMachine(mode: .usbOnly)
        _ = machine.handle(.usbAttachment(true), now: 0)
        machine.establishControl()
        machine.acceptPendingAndReady()
        _ = machine.handle(.userSelectMode(.peerWiFiOnly), now: 1)
        let wifi = machine.pendingProposal!
        _ = machine.handle(.received(.modeDecision(ModeDecision(proposalID: wifi.id, accepted: true))), now: 1)
        XCTAssertEqual(machine.candidate, .peerWiFi)

        let effects = machine.handle(.userSelectMode(.auto), now: 2)
        XCTAssertEqual(effects, [.send(.settings(SessionSettings(mode: .auto)))], "no second proposal for peer Wi-Fi")
        XCTAssertEqual(machine.candidate, .peerWiFi)
        XCTAssertEqual(machine.handle(.dataReady(.peerWiFi), now: 3), [.closeData(.usb)])
        XCTAssertEqual(machine.status, .online(.peerWiFi))
    }

    /// Defect 6: the gateway kept a path armed for a mode the client had left, for example USB
    /// after the Mac switched from USB only to Auto, until another proposal was accepted; a link
    /// of that kind arriving meanwhile was bound.
    func testGatewayDisarmsWhenSettingsLeaveTheArmedTransportsMode() {
        var gateway = connectedGateway()
        _ = gateway.handle(.usbAttachment(true), now: 0)
        let armed = gateway.handle(.received(.proposeMode(ModeProposal(id: 1, mode: .usbOnly, transport: .usb))), now: 1)
        XCTAssertTrue(armed.contains(.armData(.usb)))
        XCTAssertEqual(gateway.handle(.received(.settings(SessionSettings(mode: .auto))), now: 2), [.closeData(.usb)])
        XCTAssertNil(gateway.armed)
        XCTAssertEqual(gateway.handle(.dataLinkBound(.usb), now: 3), [.closeData(.usb)])
        XCTAssertNil(gateway.active)

        // Settings that still allow the armed path leave it alone.
        _ = gateway.handle(.received(.proposeMode(ModeProposal(id: 2, mode: .auto, transport: .peerWiFi))), now: 4)
        XCTAssertEqual(gateway.handle(.received(.settings(SessionSettings(mode: .peerWiFiOnly))), now: 5), [])
        XCTAssertEqual(gateway.armed, .peerWiFi)
    }
}
