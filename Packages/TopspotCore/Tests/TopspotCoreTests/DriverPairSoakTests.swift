import Foundation
import XCTest
import TopspotCore

// MARK: - The two drivers against each other (R7, P2.2, D1.4, D1.5, D19)
//
// SoakTests runs the two machines against each other; GatewayDriverTests and DriverReentrancyTests
// run each driver alone. Here the Mac's `SessionDriver` and the iPhone's `GatewayDriver` run
// against each other, wired as the apps wire them (Topspot/macOS/ClientController.swift and
// Topspot/iOS/GatewayController.swift, read only):
// - the Mac app's control link, data paths and wake timer, and the iPhone app's `apply`, as small
//   models of the app code: what each adapter call does to the link, what it posts back, and
//   when. Both wake timers keep only their latest request, as the apps' `WakeTimer` does.
// - every control message crosses `ControlCodec`, over a seeded BLE control link with latency;
//   a disconnect lets a queued goodbye through first, as the apps flush it.
// - data links (peer Wi-Fi, BLE, USB) bind only when the Mac opened and the iPhone armed the
//   same agreed proposal under the same control session; they set up with delays, fail, stall
//   (only the deadlines end them, D1.5), break later, and a close reaches the other end within
//   `duoCloseNotice`, except BLE data, whose close sends nothing in either app.
// - the apps post back into their drivers from inside effect callbacks: an open or arm that
//   fails at once, a sealed-credit failure inside a send (`controlProtocolFailed`), a control
//   queue too full for the iPhone's reply (`endClientSession`), the BLE data loss reported with
//   a radio loss, the read-on `then` after authentication, and status callbacks that take a
//   reading or restate cellular. The Mac's link also refuses sends (a full control queue).
// - the user connects, disconnects and changes mode; the iPhone starts and stops; BLE power,
//   range, peer Wi-Fi, the cable and cellular come and go; demand changes.
//
// After every action the world checks both ends:
// - P2.2: each machine's next deadline is its requested wake, and the pending (latest) timer is
//   at or before it, so no wake is lost.
// - D19: live data without authenticated control stops within the grace window, measured from
//   when authenticated control ended, on each end.
// - R7 (no effect against a stale state or session): each adapter call matches the state its
//   machine is in when the call runs; each app holds open exactly the paths its machine has; a
//   data link binds only within one control session and one agreed proposal.
// - D1.4: a peer Wi-Fi or USB path one end uses is open on the other end too, or the other end
//   closed it at most `duoCloseNotice` ago. BLE data is measured, not asserted (see below).
// - Only proposed and accepted paths are used; USB only under a USB-only proposal; the data
//   transports are exactly BLE, peer Wi-Fi and USB (no Personal Hotspot path exists).
// - Status converges: once faults stop and the user reconnects, both ends come online on the
//   same transport and stay there.
//
// Not asserted: BLE data closed by one end while control stays up is invisible to the other
// end in both apps (a Mac that retires BLE at a mode change, a BLE data channel that fails on
// one end); `DuoStats` counts such divergences and their longest duration. Everything is
// deterministic: a failure names the seed and step. Simulated only: no radio or device timing.

private let duoMacID = PeerID("duo-mac")
private let duoPhoneID = PeerID("duo-phone")
private let duoEpsilon: TimeInterval = 1e-6
/// The longest a data link's close takes to reach the other end (a socket or USB close).
private let duoCloseNotice: TimeInterval = 0.5

private struct DuoOptions {
    /// Mac control sends the link refuses (a full control queue); the driver treats them as loss.
    var macRefusePercent = 1
    /// Mac sends inside which a sealed credit grant fails, so the app drops control and posts
    /// the loss from inside the send (`controlProtocolFailed`).
    var creditFailurePercent = 1
    /// iPhone sends its control queue refuses, so the app ends the client after the pass.
    var phoneRefusePercent = 1
    /// Opens and arms that fail at once, posting their failure from inside the effect.
    var openFailPercent = 2
    var setupFailPercent = 8
    /// Data link setups that never complete: only the deadlines end them (D1.5).
    var stallPercent = 5
    /// BLE data channels that fail on one end only.
    var oneSidedBluetoothFailures = false
}

private struct DuoStats {
    var messages = 0
    var macOnlineChecks = 0
    var bothOnlineChecks = 0
    var graceChecks = 0
    var usbChecks = 0
    var binds = 0
    var stalls = 0
    var refusedSends = 0
    var reentrantPosts = 0
    var bluetoothDivergences = 0
    var longestBluetoothDivergence: TimeInterval = 0

    mutating func add(_ other: DuoStats) {
        messages += other.messages
        macOnlineChecks += other.macOnlineChecks
        bothOnlineChecks += other.bothOnlineChecks
        graceChecks += other.graceChecks
        usbChecks += other.usbChecks
        binds += other.binds
        stalls += other.stalls
        refusedSends += other.refusedSends
        reentrantPosts += other.reentrantPosts
        bluetoothDivergences += other.bluetoothDivergences
        longestBluetoothDivergence = max(longestBluetoothDivergence, other.longestBluetoothDivergence)
    }

    var summary: String {
        "messages \(messages), Mac online checks \(macOnlineChecks), both online \(bothOnlineChecks), "
            + "grace checks \(graceChecks), USB checks \(usbChecks), binds \(binds), stalls \(stalls), "
            + "refused sends \(refusedSends), re-entrant posts \(reentrantPosts), "
            + "BLE divergences \(bluetoothDivergences) (longest \(String(format: "%.1f", longestBluetoothDivergence)) s)"
    }
}

/// Offered load per second.
private struct DuoLoad {
    var up: Double
    var down: Double
    var queued: Int
    var age: TimeInterval
}

private enum DuoAction {
    case macWake(Int)
    case phoneWake(Int)
    case connectDone(Int)
    case authDone(Int)
    case toPhone(Int, Data)
    case toMac(Int, Data)
    case phoneLinkGone(Int)
    case macLinkGone(Int)
    case setupDone(TransportKind, Int, Int)
    case macPeerClosed(TransportKind, Int)
    case phonePeerClosed(TransportKind, Int)
    case phoneBluetoothReady(Int)
    case macReading(Int)
    case phoneSample
}

/// One end of a data path in an app: the Mac's listener or channel, the iPhone's dialer,
/// listener or channel, and, once bound, the link.
private struct DuoEnd {
    let id: Int
    /// The control link generation (session) it was opened under.
    let session: Int
    /// The agreed proposal it serves.
    let proposal: UInt32?
    /// The data link it carries, once bound.
    var link: Int? = nil
    var up: Bool { link != nil }
}

/// A wake timer that keeps only its latest request, as the apps' `WakeTimer` does (P2.2).
private final class DuoWake: WakeScheduler {
    unowned let world: DuoWorld
    let isMac: Bool
    private var token = 0
    private var pendingFire: (() -> Void)?
    /// The latest request, until it fires or a later one replaces it.
    private(set) var live: TimeInterval?

    init(world: DuoWorld, isMac: Bool) {
        self.world = world
        self.isMac = isMac
    }

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        token += 1
        live = time
        pendingFire = fire
        world.enqueue(at: time, isMac ? .macWake(token) : .phoneWake(token))
    }

    func fired(_ which: Int) {
        guard which == token, let fire = pendingFire else { return }
        pendingFire = nil
        live = nil
        fire()
    }
}

/// The Mac app's control link and data paths, as `SessionDriver` sees them.
private final class DuoMacApp: ControlLinkAdapter, DataPathAdapter {
    unowned let world: DuoWorld
    init(world: DuoWorld) { self.world = world }
    func connectControl(to peer: PeerID) { world.macConnectControl() }
    func authenticate(_ peer: PeerID) { world.macAuthenticate() }
    func disconnectControl() { world.macDisconnectControl() }
    func sendControl(_ bytes: Data) -> Bool { world.macSendControl(bytes) }
    func openData(_ kind: TransportKind) { world.macOpenData(kind) }
    func closeData(_ kind: TransportKind) { world.macDropEnd(kind) }
}

private final class DuoWorld {
    let seed: UInt64
    let options: DuoOptions
    var now: TimeInterval = 0
    var step = 0
    var failure: String?
    var stats = DuoStats()
    var rng: SplitMix64
    var timers = TimerQueue<DuoAction>()
    var recent: [String] = []
    let latency: TimeInterval
    let connectDelay: TimeInterval
    let authDelay: TimeInterval

    var macDriver: SessionDriver<SplitMix64>!
    var phoneDriver: GatewayDriver!
    var macWake: DuoWake!
    var phoneWake: DuoWake!

    // Environment.
    var quiet = false
    var macRadioOn = true
    var inRange = true
    var wifiWorks = true
    var cable: Bool
    var cellular = true
    var advertising = false
    var profile = 1
    var fromApps: UInt64 = 0
    var forApps: UInt64 = 0
    var fromInternet: UInt64 = 0
    var lastMacReadingAt: TimeInterval = 0
    var lastPhoneSampleAt: TimeInterval = 0
    var readingChain = 0
    var macSampling = false

    // The BLE control link. Each connection is a generation; each end holds the one it knows.
    var generation = 0
    var dead: Set<Int> = []
    var macConnecting: Int?
    var connectScheduled: Int?
    var macLink: Int?
    var macEstablished = false
    var goodbyeQueued = false
    var phoneLink: Int?
    /// The iPhone app's control session exists (it was running when the Mac subscribed).
    var phoneSession = false
    var phoneEstablished = false
    var phoneProven = false
    var quarantined = false
    var toPhoneTail: TimeInterval = 0
    var toMacTail: TimeInterval = 0

    // Data paths.
    var macEnds: [TransportKind: DuoEnd] = [:]
    var phoneEnds: [TransportKind: DuoEnd] = [:]
    var endIDs = 0
    var linkIDs = 0
    /// When each end let go of a bound data link, by link.
    var macDropped: [Int: TimeInterval] = [:]
    var phoneDropped: [Int: TimeInterval] = [:]
    var macProposals: [UInt32: ModeProposal] = [:]
    var phoneAccepted: Set<UInt32> = []
    /// The accepted decision the Mac driver is handling, while it is handled.
    var decisionInFlight: UInt32?

    // Invariant bookkeeping.
    var macWasNegotiating = false
    var macLastNegotiatingAt: TimeInterval = 0
    var phoneWasAuthenticated = false
    var phoneLastAuthenticatedAt: TimeInterval = 0
    var bluetoothDivergedSince: TimeInterval?
    var quietStart: TimeInterval = 0
    var quietSamples: [(time: TimeInterval, converged: Bool)] = []

    init(seed: UInt64, options: DuoOptions = DuoOptions()) {
        self.seed = seed
        self.options = options
        var rng = SplitMix64(seed: seed)
        latency = rng.pick([0, 0.02, 0.15])
        connectDelay = rng.pick([0.05, 0.3, 1.0])
        authDelay = rng.pick([0.05, 0.4, 2.0])
        cable = rng.chance(40)
        let mode = rng.pick(everyMode)
        let recovery = rng.pick(RecoverySettings.known.filter { $0.isValid })
        self.rng = rng
        var configuration = SessionConfiguration()
        configuration.recovery = recovery
        let machine = SessionMachine(pairedPeers: [duoPhoneID], localTransports: [.bluetooth, .peerWiFi, .usb],
                                     mode: mode, configuration: configuration, random: SplitMix64(seed: seed ^ 0xD00D))
        let macTimer = DuoWake(world: self, isMac: true)
        let phoneTimer = DuoWake(world: self, isMac: false)
        macWake = macTimer
        phoneWake = phoneTimer
        let app = DuoMacApp(world: self)
        macDriver = SessionDriver(machine: machine, policy: TransportPolicy(), random: SplitMix64(seed: seed ^ 0xC0DE),
                                  control: app, data: app, scheduler: macTimer, clock: { [unowned self] in self.now })
        phoneDriver = GatewayDriver(machine: GatewayMachine(pairedClients: [duoMacID],
                                                            localTransports: [.bluetooth, .peerWiFi, .usb]),
                                    scheduler: phoneTimer, clock: { [unowned self] in self.now })
        macDriver.onStatus = { [unowned self] _ in
            // A status change refreshes the menu, which may read the counters: queued (R7).
            guard !self.quiet, self.rng.chance(5) else { return }
            self.stats.reentrantPosts += 1
            self.macReadingNow()
        }
        phoneDriver.onEffects = { [unowned self] effects in self.phoneApply(effects) }
        phoneDriver.onStatus = { [unowned self] _ in
            // A cellular path update that restates the current value, posted mid-pass (R7).
            guard !self.quiet, self.rng.chance(5) else { return }
            self.stats.reentrantPosts += 1
            self.phoneDriver.post(.cellularChanged(self.cellular))
        }
    }

    // MARK: Running

    /// Runs `steps` random steps with faults; returns the first violation.
    func run(steps: Int) -> String? {
        start()
        for index in 0..<steps {
            guard failure == nil else { break }
            step = index
            advance(to: now + stepLength())
            guard failure == nil else { break }
            external()
            settle()
        }
        return failure
    }

    /// Runs `faultSteps` steps with faults, then puts everything right, reconnects as a user
    /// would, and runs `quietSeconds` with demand only. Returns the first violation, or why the
    /// ends did not converge.
    func runToQuiet(faultSteps: Int, quietSeconds: TimeInterval) -> String? {
        _ = run(steps: faultSteps)
        guard failure == nil else { return failure }
        becomeQuiet()
        settle()
        while failure == nil && now < quietStart + quietSeconds {
            step += 1
            advance(to: min(quietStart + quietSeconds, now + stepLength()))
        }
        guard failure == nil else { return failure }
        guard let first = quietSamples.first(where: { $0.converged })?.time else {
            fail("the ends never came online together in \(quietSeconds) s without faults")
            return failure
        }
        check(first - quietStart <= 120, "the ends came online together only \(first - quietStart) s after faults stopped")
        let window: TimeInterval = 120
        let windowStart = now - window
        var together: TimeInterval = 0
        for (index, sample) in quietSamples.enumerated() where sample.converged {
            let end = index + 1 < quietSamples.count ? quietSamples[index + 1].time : now
            let begin = max(sample.time, windowStart)
            if end > begin { together += end - begin }
        }
        check(together >= 0.8 * window,
              "in the last \(window) s without faults the ends were online together for only \(together) s")
        return failure
    }

    func start() {
        setCellular(cellular)
        phoneStart()
        if cable { macDriver.post(.usbAttachment(true)) }
        macDriver.post(.bluetoothChanged(.poweredOn))
        userConnect()
        enqueue(at: 0.75, .phoneSample)
        settle()
    }

    func stepLength() -> TimeInterval {
        rng.chance(6) ? 5 + 40 * rng.unit() : 0.05 + 2 * rng.unit()
    }

    func enqueue(at time: TimeInterval, _ action: DuoAction) {
        timers.schedule(at: max(time, now), action)
    }

    func advance(to time: TimeInterval) {
        var actions = 0
        while failure == nil, let entry = timers.next(notAfter: time) {
            actions += 1
            if actions > 100_000 { return fail("more than 100000 actions before t=\(time): something reschedules itself") }
            now = max(now, entry.time)
            perform(entry.action)
            checkAll()
        }
        now = max(now, time)
        checkAll()
    }

    func settle() { advance(to: now) }

    func perform(_ action: DuoAction) {
        switch action {
        case .macReading, .phoneSample: break
        default: note("\(action)")
        }
        switch action {
        case .macWake(let token): macWake.fired(token)
        case .phoneWake(let token): phoneWake.fired(token)
        case .connectDone(let link): connectDone(link)
        case .authDone(let link): authDone(link)
        case .toPhone(let link, let bytes): deliverToPhone(link, bytes)
        case .toMac(let link, let bytes): deliverToMac(link, bytes)
        case .phoneLinkGone(let link): phoneLinkGone(link)
        case .macLinkGone(let link): macLinkGone(link)
        case .setupDone(let kind, let macEnd, let phoneEnd): setupDone(kind, macEnd, phoneEnd)
        case .macPeerClosed(let kind, let id): macPeerClosed(kind, id)
        case .phonePeerClosed(let kind, let id): phonePeerClosed(kind, id)
        case .phoneBluetoothReady(let id): phoneBluetoothReady(id)
        case .macReading(let chain): macReading(chain)
        case .phoneSample: phoneSample()
        }
    }

    // MARK: Failure reporting

    func note(_ what: String) {
        if recent.count == 24 { recent.removeFirst() }
        recent.append(String(format: "%.3f ", now) + what)
    }

    func fail(_ what: String) {
        guard failure == nil else { return }
        failure = "seed 0x\(String(seed, radix: 16)) step \(step) t=\(String(format: "%.3f", now)): \(what)\n  recent:\n    "
            + recent.joined(separator: "\n    ")
    }

    func check(_ condition: Bool, _ what: @autoclosure () -> String) {
        if !condition { fail(what()) }
    }

    func text<T>(_ value: T?) -> String { value.map { "\($0)" } ?? "none" }

    func decodeOrFail(_ bytes: Data) -> ControlMessage? {
        do {
            return try ControlCodec.decode(bytes)
        } catch {
            fail("a control message did not decode: \(error)")
            return nil
        }
    }

    func noticeDelay() -> TimeInterval { 0.02 + 0.45 * rng.unit() }

    // MARK: The Mac app

    func userConnect() {
        note("Connect")
        macDriver.post(.userConnect(duoPhoneID))
        // The app starts its sampler with the session.
        readingChain += 1
        enqueue(at: now + 0.05, .macReading(readingChain))
    }

    func macConnectControl() {
        check(macDriver.machine.controlConnecting, "connectControl ran while the Mac's machine is not connecting")
        macLink = nil
        macEstablished = false
        goodbyeQueued = false
        generation += 1
        macConnecting = generation
        maybeFind()
    }

    /// The Mac's scan finds the iPhone once it advertises in range; otherwise the connection
    /// deadline ends the attempt (D1.6).
    func maybeFind() {
        guard let attempt = macConnecting, connectScheduled != attempt, advertising, inRange, macRadioOn else { return }
        connectScheduled = attempt
        enqueue(at: now + connectDelay, .connectDone(attempt))
    }

    func connectDone(_ link: Int) {
        guard macConnecting == link else { return }
        macConnecting = nil
        guard advertising && inRange && macRadioOn else {
            // didFailToConnect: the app reports the failed attempt.
            macDriver.post(.controlLost)
            return
        }
        // The iPhone hears its old central go before the new one subscribes.
        if let old = phoneLink { phoneLinkGone(old) }
        macLink = link
        phoneLink = link
        phoneSession = false
        phoneEstablished = false
        phoneProven = false
        quarantined = false
        toPhoneTail = now
        toMacTail = now
        let phoneFirst = rng.chance(50)
        if phoneFirst { phoneSubscribed() }
        if macLink == link { macDriver.post(.controlConnected(duoPhoneID)) }
        if !phoneFirst && phoneLink == link { phoneSubscribed() }
    }

    func macAuthenticate() {
        let machine = macDriver.machine
        check(machine.controlUp && !machine.authorized, "authenticate ran while the Mac's machine is not authenticating")
        guard let link = macLink else { return fail("authenticate ran with no control link in the Mac app") }
        enqueue(at: now + authDelay * (0.5 + rng.unit()), .authDone(link))
    }

    /// The Noise handshake completes when the iPhone app has a control session to answer it.
    func authDone(_ link: Int) {
        guard macLink == link, phoneLink == link, !dead.contains(link), phoneSession, !quarantined else { return }
        phoneEstablished = true
        macEstablished = true
        macDriver.post(.peerAuthenticated(duoPhoneID))
    }

    /// The app's disconnect is quiet (B2.4): its machine hears nothing from it. A queued goodbye
    /// reaches the iPhone before the link ends.
    func macDisconnectControl() {
        let held = macLink ?? macConnecting
        macLink = nil
        macConnecting = nil
        macEstablished = false
        let flush = goodbyeQueued
        goodbyeQueued = false
        guard let link = held, phoneLink == link else { return }
        enqueue(at: (flush ? max(now, toPhoneTail) : now) + 0.3 * rng.unit(), .phoneLinkGone(link))
    }

    func macSendControl(_ bytes: Data) -> Bool {
        guard let message = decodeOrFail(bytes) else { return false }
        let machine = macDriver.machine
        if message != .goodbye {
            check(machine.peerMessagesAccepted, "the Mac sent \(message) without authenticated control")
        }
        if case .proposeMode(let proposal) = message {
            check(machine.pendingProposal == proposal, "the Mac sent \(proposal), but its pending proposal is \(text(machine.pendingProposal))")
            check(proposal.mode.allowedTransports.contains(proposal.transport), "the Mac proposed \(proposal.transport) under \(proposal.mode)")
            macProposals[proposal.id] = proposal
        }
        guard let link = macLink, macEstablished else { return false }
        // B2.4: a BLE proposal marks the data boundary; the app closes BLE data still open.
        if case .proposeMode(let proposal) = message, proposal.transport == .bluetooth, macEnds[.bluetooth] != nil {
            macDropEnd(.bluetooth)
        }
        if !quiet && rng.chance(options.macRefusePercent) {
            stats.refusedSends += 1
            note("the Mac's control queue refuses \(message)")
            return false
        }
        if !quiet && rng.chance(options.creditFailurePercent) {
            // `controlProtocolFailed` from inside the send: drop control, post the loss and the
            // BLE data loss (queued, R7). The message never leaves.
            stats.reentrantPosts += 1
            note("a sealed credit grant fails inside the Mac's send of \(message)")
            macDisconnectControl()
            macDriver.post(.controlLost)
            if macEnds[.bluetooth] != nil { macFailBluetoothData() }
            return true
        }
        if message == .goodbye { goodbyeQueued = true }
        toPhoneTail = max(toPhoneTail, now + latency)
        enqueue(at: toPhoneTail, .toPhone(link, bytes))
        return true
    }

    func deliverToMac(_ link: Int, _ bytes: Data) {
        guard macLink == link, macEstablished, !dead.contains(link) else { return }
        stats.messages += 1
        guard let message = decodeOrFail(bytes) else { return }
        if case .modeDecision(let decision) = message, decision.accepted,
           macDriver.machine.pendingProposal?.id == decision.proposalID {
            decisionInFlight = decision.proposalID
        }
        macDriver.receiveControl(bytes)
        decisionInFlight = nil
    }

    func macOpenData(_ kind: TransportKind) {
        let machine = macDriver.machine
        check(TransportKind.allCases.contains(kind), "the Mac opened \(kind)")
        check(machine.candidate == kind && machine.peerMessagesAccepted,
              "openData(\(kind)) ran while the Mac's candidate is \(text(machine.candidate))")
        check(macEnds[kind] == nil, "the Mac opened \(kind) while it already holds it")
        check(decisionInFlight != nil, "the Mac opened \(kind) outside an accepted decision")
        let failsAtOnce = !quiet && rng.chance(options.openFailPercent)
        guard let link = macLink, macEstablished, !failsAtOnce else {
            // As `openData` does when it cannot start: posted from inside the effect (R7).
            stats.reentrantPosts += 1
            macDriver.post(.dataFailed(kind))
            return
        }
        endIDs += 1
        macEnds[kind] = DuoEnd(id: endIDs, session: link, proposal: decisionInFlight)
        tryBind(kind)
    }

    /// The Mac's end of `kind` goes away. A bound peer Wi-Fi or USB link closes under the iPhone
    /// too; a BLE data close sends nothing, as in the apps.
    func macDropEnd(_ kind: TransportKind) {
        guard let end = macEnds.removeValue(forKey: kind), let link = end.link else { return }
        macDropped[link] = now
        if kind != .bluetooth, let other = phoneEnds[kind], other.link == link {
            enqueue(at: now + noticeDelay(), .phonePeerClosed(kind, other.id))
        }
    }

    /// The link closed under the Mac app (`dataEvent(.closed)`): it reports the failure.
    func macPeerClosed(_ kind: TransportKind, _ id: Int) {
        guard macEnds[kind]?.id == id else { return }
        macDropEnd(kind)
        macDriver.post(.dataFailed(kind))
    }

    /// `failBluetoothData`: BLE data closes and is reported failed.
    func macFailBluetoothData() {
        macDropEnd(.bluetooth)
        macDriver.post(.dataFailed(.bluetooth))
    }

    /// `onLinkLost`: the loss, then the BLE data that rode the link.
    func macLinkGone(_ link: Int) {
        guard macLink == link else { return }
        macLink = nil
        macEstablished = false
        let hadBluetoothData = macEnds[.bluetooth] != nil
        macDriver.post(.controlLost)
        if hadBluetoothData { macFailBluetoothData() }
    }

    func macReading(_ chain: Int) {
        guard chain == readingChain else { return }
        if macDriver.machine.isStarted {
            macSampling = true
            macReadingNow()
        } else if macSampling {
            macSampling = false
            macDriver.resetDemand()
        }
        let next = macSampling ? macDriver.recommendedSampleInterval : 1
        enqueue(at: now + max(0.25, next), .macReading(chain))
    }

    func macReadingNow() {
        let machine = macDriver.machine
        guard machine.isStarted else { return }
        let load = currentLoad()
        let elapsed = max(0, now - lastMacReadingAt)
        lastMacReadingAt = now
        fromApps &+= UInt64(load.up * elapsed)
        forApps &+= UInt64(load.down * elapsed)
        let healthy = machine.controlUp && inRange && macRadioOn
        _ = macDriver.record(DemandReading(time: now, bytesFromApps: fromApps, bytesForApps: forApps,
                                           queuedBytes: load.queued, oldestQueuedAge: load.age),
                             bluetoothDataHealthy: healthy)
    }

    // MARK: The iPhone app

    func phoneStart() {
        guard !phoneDriver.machine.running else { return }
        note("iPhone Start")
        phoneDriver.post(.usbAttachment(true))
        phoneDriver.post(.userStart)
        // A Mac that subscribed while stopped now gets a control session.
        if phoneLink != nil, !quarantined, !phoneSession {
            phoneSession = true
            phoneDriver.post(.controlConnected)
        }
    }

    func phoneStop() {
        guard phoneDriver.machine.running else { return }
        note("iPhone Stop")
        phoneDriver.post(.userStop)
        for kind in TransportKind.allCases { phoneDropEnd(kind) }
        phoneSession = false
        phoneEstablished = false
    }

    /// `onClientSubscribed`: a control session only while running.
    func phoneSubscribed() {
        guard phoneDriver.machine.running else { return }
        phoneSession = true
        phoneDriver.post(.controlConnected)
    }

    func deliverToPhone(_ link: Int, _ bytes: Data) {
        guard phoneLink == link, !dead.contains(link), !quarantined, phoneSession, phoneEstablished else { return }
        stats.messages += 1
        guard !phoneProven else { return phoneReceivedControl(bytes) }
        phoneProven = true
        // The first message that opens proves the Mac; read on once the machine took it (R7).
        phoneDriver.post(.clientAuthenticated(duoMacID)) { [unowned self] in self.phoneReceivedControl(bytes) }
    }

    func phoneReceivedControl(_ bytes: Data) {
        guard !quarantined else { return }
        guard phoneDriver.machine.client == duoMacID else { return phoneEndClientSession() }
        guard let message = decodeOrFail(bytes) else { return }
        phoneDriver.post(.received(message))
    }

    /// The app's `apply`, for one pass of the gateway driver.
    func phoneApply(_ effects: [GatewayEffect]) {
        let machine = phoneDriver.machine
        var controlBroken = false
        for effect in effects {
            switch effect {
            case .startAdvertising:
                advertising = true
                maybeFind()
            case .stopAdvertising:
                advertising = false
                phoneResetLink()
            case .send(let message):
                if message != .goodbye {
                    check(machine.controlUp && machine.client != nil, "the iPhone sent \(message) without a client on control")
                }
                guard !controlBroken, phoneEstablished, let link = phoneLink else { continue }
                if !quiet && rng.chance(options.phoneRefusePercent) {
                    stats.refusedSends += 1
                    note("the iPhone's control queue refuses \(message)")
                    controlBroken = true
                    continue
                }
                let bytes: Data
                do {
                    bytes = try ControlCodec.encode(message)
                } catch {
                    fail("\(message) did not encode: \(error)")
                    continue
                }
                toMacTail = max(toMacTail, now + latency)
                enqueue(at: toMacTail, .toMac(link, bytes))
            case .armData(let kind):
                check(machine.armed == kind, "armData(\(kind)) ran while the iPhone has \(text(machine.armed)) armed")
                if controlBroken { continue }
                phoneArm(kind, effects: effects)
            case .closeData(let kind):
                phoneDropEnd(kind)
            case .disconnectControl:
                phoneDropControl()
            case .wake:
                fail("the gateway driver passed a wake to onEffects")
            }
        }
        if controlBroken { phoneEndClientSession() }
    }

    func phoneArm(_ kind: TransportKind, effects: [GatewayEffect]) {
        check(TransportKind.allCases.contains(kind), "the iPhone armed \(kind)")
        var accepted: UInt32?
        for case .send(.modeDecision(let decision)) in effects where decision.accepted {
            accepted = decision.proposalID
        }
        if let id = accepted {
            check(macProposals[id]?.transport == kind,
                  "the iPhone armed \(kind) for proposal \(id), which the Mac sent as \(text(macProposals[id]))")
            phoneAccepted.insert(id)
        } else {
            fail("the iPhone armed \(kind) without accepting a proposal in the same pass")
        }
        guard let link = phoneLink, phoneEstablished, phoneDriver.machine.client == duoMacID else {
            // As `arm` does with no session or key: queued behind the rest of the pass (R7).
            stats.reentrantPosts += 1
            phoneDriver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
            return
        }
        if let existing = phoneEnds[kind] {
            // A bound peer Wi-Fi or USB link keeps its slot: `adopt` refuses a second one while it
            // is open. BLE has one session: a new arm closes the old one first.
            if existing.up && kind != .bluetooth { return }
            phoneDropEnd(kind)
        }
        if !quiet && rng.chance(options.openFailPercent) {
            // A BLE session or USB listener that cannot start: closed and reported from inside
            // the pass, queued behind it (R7).
            stats.reentrantPosts += 1
            phoneDriver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
            return
        }
        endIDs += 1
        phoneEnds[kind] = DuoEnd(id: endIDs, session: link, proposal: accepted)
        if kind == .bluetooth { enqueue(at: now + 15, .phoneBluetoothReady(endIDs)) }
        tryBind(kind)
    }

    /// The iPhone's end of `kind` goes away (`close`): a bound peer Wi-Fi or USB link closes
    /// under the Mac too; BLE data sends nothing.
    func phoneDropEnd(_ kind: TransportKind) {
        guard let end = phoneEnds.removeValue(forKey: kind), let link = end.link else { return }
        phoneDropped[link] = now
        if kind != .bluetooth, let other = macEnds[kind], other.link == link {
            enqueue(at: now + noticeDelay(), .macPeerClosed(kind, other.id))
        }
    }

    func phoneHasPath(_ kind: TransportKind) -> Bool {
        let machine = phoneDriver.machine
        return phoneEnds[kind] != nil || machine.armed == kind || machine.active == kind
    }

    /// `closeAndReport`.
    func phoneCloseAndReport(_ kind: TransportKind) {
        phoneDropEnd(kind)
        phoneDriver.post(.dataLinkClosed(kind))
    }

    /// `linkFailed`.
    func phoneLinkFailed(_ kind: TransportKind) {
        phoneDropEnd(kind)
        phoneDriver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
    }

    func phonePeerClosed(_ kind: TransportKind, _ id: Int) {
        guard phoneEnds[kind]?.id == id else { return }
        phoneLinkFailed(kind)
    }

    /// The app's BLE ready timeout: an armed BLE session not established in 15 s fails.
    func phoneBluetoothReady(_ id: Int) {
        guard let end = phoneEnds[.bluetooth], end.id == id, !end.up else { return }
        phoneLinkFailed(.bluetooth)
    }

    /// `dropControl`: the machine asked for the link to end.
    func phoneDropControl() {
        phoneSession = false
        phoneEstablished = false
        phoneProven = false
        if phoneHasPath(.bluetooth) { phoneCloseAndReport(.bluetooth) }
        phoneResetLink()
    }

    /// `endClientSession`: a protocol failure; every path closes before the machine hears of the
    /// loss. Inside a pass all of it is queued behind the pass (R7).
    func phoneEndClientSession() {
        guard !quarantined else { return }
        quarantined = true
        phoneSession = false
        phoneEstablished = false
        stats.reentrantPosts += 1
        note("the iPhone ends its client session")
        for kind in TransportKind.allCases where phoneHasPath(kind) { phoneCloseAndReport(kind) }
        phoneDriver.post(.controlLost)
        phoneResetLink()
    }

    /// `resetBluetoothLink` with the loss already reported: the Mac sees its link end once what
    /// the iPhone queued has gone out.
    func phoneResetLink() {
        guard let link = phoneLink else { return }
        phoneLink = nil
        phoneSession = false
        phoneEstablished = false
        phoneProven = false
        guard macLink == link else { return }
        enqueue(at: max(now, toMacTail) + 0.01 + 0.2 * rng.unit(), .macLinkGone(link))
    }

    /// `onClientGone`: BLE data that rode the link closes first, then the loss.
    func phoneLinkGone(_ link: Int) {
        guard phoneLink == link else { return }
        phoneLink = nil
        phoneSession = false
        phoneEstablished = false
        phoneProven = false
        quarantined = false
        if phoneHasPath(.bluetooth) { phoneCloseAndReport(.bluetooth) }
        phoneDriver.post(.controlLost)
    }

    func phoneSample() {
        let load = currentLoad()
        let elapsed = max(0, now - lastPhoneSampleAt)
        lastPhoneSampleAt = now
        fromInternet &+= UInt64(load.down * elapsed)
        let queue: (bytes: Int, oldestAge: TimeInterval) = (bytes: load.queued / 2, oldestAge: load.age)
        phoneDriver.sampleDemand(bytesFromInternet: Int64(clamping: fromInternet), bluetoothQueue: { queue })
        enqueue(at: now + max(0.25, phoneDriver.sampleInterval(unattended: 5)), .phoneSample)
    }

    // MARK: Data links

    func tryBind(_ kind: TransportKind) {
        guard let macEnd = macEnds[kind], let phoneEnd = phoneEnds[kind], !macEnd.up, !phoneEnd.up else { return }
        check(macEnd.session == phoneEnd.session,
              "a \(kind) link would bind the Mac's session \(macEnd.session) to the iPhone's session \(phoneEnd.session)")
        check(macEnd.proposal == phoneEnd.proposal,
              "a \(kind) link would bind the Mac's proposal \(text(macEnd.proposal)) to the iPhone's \(text(phoneEnd.proposal))")
        let setup: TimeInterval
        switch kind {
        case .bluetooth: setup = 0.3 + 0.7 * rng.unit()
        case .peerWiFi: setup = 0.4 + 2.0 * rng.unit()
        case .usb: setup = 0.2 + 0.3 * rng.unit()
        }
        enqueue(at: now + setup, .setupDone(kind, macEnd.id, phoneEnd.id))
    }

    func usable(_ kind: TransportKind) -> Bool {
        switch kind {
        case .peerWiFi: return wifiWorks
        case .usb: return cable
        case .bluetooth:
            guard let link = macLink, phoneLink == link else { return false }
            return !dead.contains(link) && inRange && macRadioOn
        }
    }

    func setupDone(_ kind: TransportKind, _ macID: Int, _ phoneID: Int) {
        guard var macEnd = macEnds[kind], var phoneEnd = phoneEnds[kind], macEnd.id == macID, phoneEnd.id == phoneID,
              !macEnd.up, !phoneEnd.up else { return }
        if !quiet && rng.chance(options.stallPercent) {
            stats.stalls += 1
            return note("\(kind) setup stalls")
        }
        guard usable(kind) && (quiet || !rng.chance(options.setupFailPercent)) else {
            // The Mac's listener or channel fails, the iPhone's dialer gives up, or both; with
            // neither, the deadlines end it (D1.5).
            if rng.chance(60) {
                macEnds.removeValue(forKey: kind)
                macDriver.post(.dataFailed(kind))
            }
            if rng.chance(60) { phoneLinkFailed(kind) }
            return
        }
        linkIDs += 1
        macEnd.link = linkIDs
        phoneEnd.link = linkIDs
        macEnds[kind] = macEnd
        phoneEnds[kind] = phoneEnd
        stats.binds += 1
        let macFirst = rng.chance(50)
        if macFirst { macDriver.post(.dataReady(kind)) }
        phoneDriver.post(.dataLinkBound(kind), tracing: [.dataLinkReady(kind)])
        if !macFirst { macDriver.post(.dataReady(kind)) }
    }

    /// A bound link breaks: each end hears its own close.
    func breakLink(_ kind: TransportKind) {
        if let end = macEnds[kind], end.up { enqueue(at: now + noticeDelay(), .macPeerClosed(kind, end.id)) }
        if let end = phoneEnds[kind], end.up { enqueue(at: now + noticeDelay(), .phonePeerClosed(kind, end.id)) }
    }

    func currentLoad() -> DuoLoad {
        switch profile {
        case 0: return DuoLoad(up: 0, down: 0, queued: 0, age: 0)
        case 2: return DuoLoad(up: 5_000, down: 75_000, queued: 20_000, age: 0.2)
        case 3:
            return Int(now) % 4 < 2 ? DuoLoad(up: 5_000, down: 60_000, queued: 0, age: 0)
                : DuoLoad(up: 300, down: 700, queued: 0, age: 0)
        default: return DuoLoad(up: 500, down: 1_500, queued: 0, age: 0)
        }
    }

    // MARK: Environment and user

    /// The BLE radio link drops under both ends; each hears it after its own delay.
    func radioLoss() {
        if let link = macLink {
            dead.insert(link)
            enqueue(at: now + 1.5 * rng.unit(), .macLinkGone(link))
        }
        if let link = phoneLink {
            dead.insert(link)
            enqueue(at: now + 1.5 * rng.unit(), .phoneLinkGone(link))
        }
    }

    func macRadio(on: Bool) {
        guard on != macRadioOn else { return }
        macRadioOn = on
        note(on ? "Mac Bluetooth on" : "Mac Bluetooth off")
        if on {
            macDriver.post(.bluetoothChanged(.poweredOn))
            maybeFind()
        } else {
            macConnecting = nil
            macDriver.post(.bluetoothChanged(.poweredOff))
            radioLoss()
        }
    }

    func setCable(_ attached: Bool) {
        guard attached != cable else { return }
        cable = attached
        note(attached ? "cable attached" : "cable detached")
        guard !attached else { return macDriver.post(.usbAttachment(true)) }
        // The Mac's USB link, or an open still waiting on usbmuxd, ends with the cable and is
        // reported; the iPhone hears its end close.
        if macEnds[.usb] != nil {
            macDropEnd(.usb)
            macDriver.post(.dataFailed(.usb))
        }
        macDriver.post(.usbAttachment(false))
    }

    func setCellular(_ available: Bool) {
        cellular = available
        note(available ? "cellular on" : "cellular off")
        phoneDriver.post(.cellularChanged(available))
    }

    func reconnect() {
        if macDriver.machine.target != nil {
            note("Disconnect")
            macDriver.post(.userDisconnect)
        }
        userConnect()
    }

    func oneSidedBluetoothFailure() {
        guard macEnds[.bluetooth]?.up == true, phoneEnds[.bluetooth]?.up == true else { return }
        if rng.chance(50) {
            note("the Mac's BLE data channel fails")
            macFailBluetoothData()
        } else {
            note("the iPhone's BLE data channel fails")
            phoneLinkFailed(.bluetooth)
        }
    }

    /// One user or environment event.
    func external() {
        let status = macDriver.machine.status
        if !macRadioOn && rng.chance(25) { return macRadio(on: true) }
        if !inRange && rng.chance(25) {
            inRange = true
            note("back in range")
            return maybeFind()
        }
        if !phoneDriver.machine.running && rng.chance(25) { return phoneStart() }
        if !wifiWorks && rng.chance(15) {
            wifiWorks = true
            return note("peer Wi-Fi works")
        }
        if !cellular && rng.chance(20) { return setCellular(true) }
        if case .offline = status, rng.chance(10) { return reconnect() }
        if status == .stopped && rng.chance(20) { return userConnect() }
        switch rng.below(1000) {
        case ..<200:
            profile = rng.below(4)
        case ..<260:
            let mode = rng.pick(everyMode)
            note("select \(mode)")
            macDriver.post(.userSelectMode(mode))
        case ..<272:
            note("Disconnect")
            macDriver.post(.userDisconnect)
        case ..<285:
            macRadio(on: false)
        case ..<335:
            note("the BLE link drops")
            radioLoss()
        case ..<350:
            if inRange {
                inRange = false
                note("out of range")
                radioLoss()
            }
        case ..<390:
            setCable(!cable)
        case ..<405:
            if cellular { setCellular(false) }
        case ..<425:
            if wifiWorks {
                wifiWorks = false
                note("peer Wi-Fi stops working")
                breakLink(.peerWiFi)
            }
        case ..<475:
            let up = TransportKind.allCases.filter { macEnds[$0]?.up == true || phoneEnds[$0]?.up == true }
            if !up.isEmpty {
                let kind = rng.pick(up)
                note("the \(kind) data link fails")
                breakLink(kind)
            }
        case ..<483:
            phoneStop()
        case ..<503 where options.oneSidedBluetoothFailures:
            oneSidedBluetoothFailure()
        default:
            break
        }
    }

    /// Faults stop, everything is put right, and the user reconnects.
    func becomeQuiet() {
        quiet = true
        note("faults stop")
        macRadio(on: true)
        if !inRange {
            inRange = true
            maybeFind()
        }
        wifiWorks = true
        setCable(true)
        if !cellular { setCellular(true) }
        phoneStart()
        profile = 1
        reconnect()
        quietStart = now
    }

    // MARK: Invariants

    func checkAll() {
        guard failure == nil else { return }
        let mac = macDriver.machine
        let gateway = phoneDriver.machine

        // P2.2: every deadline has a wake at or before it on a timer that keeps only the latest.
        if let deadline = mac.nextDeadline {
            check(mac.scheduledWake == deadline, "the Mac's requested wake \(text(mac.scheduledWake)) is not its next deadline \(deadline)")
            check((macWake.live ?? .infinity) <= deadline + duoEpsilon,
                  "the Mac's pending wake \(text(macWake.live)) is not at or before its next deadline \(deadline)")
        }
        if let deadline = gateway.nextDeadline {
            check(gateway.scheduledWake == deadline,
                  "the iPhone's requested wake \(text(gateway.scheduledWake)) is not its next deadline \(deadline)")
            check((phoneWake.live ?? .infinity) <= deadline + duoEpsilon,
                  "the iPhone's pending wake \(text(phoneWake.live)) is not at or before its next deadline \(deadline)")
        }

        // D19: live data without authenticated control ends within the grace window.
        let negotiating = mac.peerMessagesAccepted
        if negotiating || macWasNegotiating { macLastNegotiatingAt = now }
        macWasNegotiating = negotiating
        if let active = mac.active, !negotiating {
            stats.graceChecks += 1
            check(now - macLastNegotiatingAt <= graceSeconds + duoEpsilon,
                  "the Mac still uses \(active) \(now - macLastNegotiatingAt) s after authenticated control ended")
        }
        let authenticated = gateway.running && gateway.controlUp && gateway.client != nil
            && gateway.authenticationDeadline == nil
        if authenticated || phoneWasAuthenticated { phoneLastAuthenticatedAt = now }
        phoneWasAuthenticated = authenticated
        if let active = gateway.active, !authenticated {
            stats.graceChecks += 1
            check(now - phoneLastAuthenticatedAt <= graceSeconds + duoEpsilon,
                  "the iPhone still serves \(active) \(now - phoneLastAuthenticatedAt) s after authenticated control ended")
        }

        // R7: each app holds open exactly the paths its machine has.
        for kind in TransportKind.allCases where macEnds[kind] != nil {
            check(kind == mac.active || kind == mac.candidate,
                  "the Mac app holds \(kind) open; its machine has active \(text(mac.active)), candidate \(text(mac.candidate))")
        }
        if let active = mac.active {
            check(macEnds[active]?.up == true, "the Mac's machine uses \(active) with no link in the app")
        }
        if let candidate = mac.candidate {
            check(macEnds[candidate] != nil, "the Mac's machine waits for \(candidate) with nothing opening it in the app")
            check(mac.peerMessagesAccepted, "the Mac waits for \(candidate) without authenticated control")
        }
        for kind in TransportKind.allCases where phoneEnds[kind] != nil {
            check(kind == gateway.armed || kind == gateway.active,
                  "the iPhone app holds \(kind); its machine has armed \(text(gateway.armed)), active \(text(gateway.active))")
        }
        if let active = gateway.active {
            // A BLE re-arm replaces the session under an active BLE path until it binds or fails.
            let end = phoneEnds[active]
            check(end != nil && (end?.up == true || active == .bluetooth),
                  "the iPhone's machine serves \(active) with no link in the app")
        }
        if let armed = gateway.armed, armed != gateway.active {
            check(phoneEnds[armed] != nil, "the iPhone's machine has \(armed) armed with nothing armed in the app")
            check(authenticated, "the iPhone has \(armed) armed without an authenticated client")
        }

        // D1.4: a path one end uses is open on the other, or was closed there a moment ago. BLE
        // data dies with control, so a BLE divergence counts only while both ends hold control.
        var bluetoothDiverged = false
        let bothControl = negotiating && authenticated
        for kind in TransportKind.allCases {
            if mac.active == kind, let link = macEnds[kind]?.link, phoneEnds[kind]?.link != link {
                if kind == .bluetooth {
                    bluetoothDiverged = bothControl
                } else {
                    let since = phoneDropped[link].map { now - $0 }
                    check(since.map { $0 <= duoCloseNotice + duoEpsilon } == true,
                          "the Mac still uses \(kind) link \(link), which the iPhone closed \(text(since)) s ago")
                }
            }
            if gateway.active == kind, let link = phoneEnds[kind]?.link, macEnds[kind]?.link != link {
                if kind == .bluetooth {
                    bluetoothDiverged = bluetoothDiverged || bothControl
                } else {
                    let since = macDropped[link].map { now - $0 }
                    check(since.map { $0 <= duoCloseNotice + duoEpsilon } == true,
                          "the iPhone still serves \(kind) link \(link), which the Mac closed \(text(since)) s ago")
                }
            }
        }
        if bluetoothDiverged {
            if let since = bluetoothDivergedSince {
                stats.longestBluetoothDivergence = max(stats.longestBluetoothDivergence, now - since)
            } else {
                bluetoothDivergedSince = now
                stats.bluetoothDivergences += 1
            }
        } else {
            bluetoothDivergedSince = nil
        }

        // Only proposed and accepted paths carry data; USB only under USB only.
        if let active = mac.active, let end = macEnds[active] {
            let agreed = end.proposal.flatMap { macProposals[$0] }
            check(agreed?.transport == active && end.proposal.map { phoneAccepted.contains($0) } == true,
                  "the Mac uses \(active) under \(text(agreed)), which the iPhone did not accept")
            if active == .usb {
                stats.usbChecks += 1
                check(agreed?.mode == .usbOnly, "the Mac uses USB under a proposal for \(text(agreed?.mode))")
            }
        }
        if let active = gateway.active, let end = phoneEnds[active] {
            check(end.proposal.map { phoneAccepted.contains($0) && macProposals[$0]?.transport == active } == true,
                  "the iPhone serves \(active) under proposal \(text(end.proposal)), which it did not accept for it")
        }

        var together = false
        if case .online(let kind) = mac.status {
            stats.macOnlineChecks += 1
            if gateway.status == .serving(duoMacID, kind) {
                together = true
                stats.bothOnlineChecks += 1
            }
        }
        if quiet { quietSamples.append((time: now, converged: together)) }
    }
}

// MARK: - Runs

final class DriverPairSoakTests: XCTestCase {

    /// A deliberate reconnect replaces both ends without relying on an unnegotiated BLE close.
    /// Late callbacks for the old endpoints must not erase a replacement of the same kind.
    /// This is a generation-scoped local-adapter/control fixture, not a remote-close signal.
    func testManualReconnectFencesDuplicateOldBLEEndCallbacks() throws {
        let world = DuoWorld(seed: 0xB1_E0)
        world.quiet = true
        world.profile = 0
        world.cable = false
        world.macDriver.post(.userSelectMode(.bluetoothOnly))
        world.start()
        world.advance(to: 10)
        let oldMac = try XCTUnwrap(world.macEnds[.bluetooth])
        let oldPhone = try XCTUnwrap(world.phoneEnds[.bluetooth])
        let oldControl = try XCTUnwrap(world.macLink)
        let oldData = try XCTUnwrap(oldMac.link)
        XCTAssertEqual(oldData, oldPhone.link)

        world.phoneLinkFailed(.bluetooth)
        world.reconnect()
        world.advance(to: 25)
        let current = try XCTUnwrap(world.macEnds[.bluetooth]?.link)
        XCTAssertNotEqual(current, oldData)
        XCTAssertNotEqual(world.macLink, oldControl)
        XCTAssertEqual(world.phoneEnds[.bluetooth]?.link, current)

        // Old endpoint callbacks and an old cellular report arrive twice after a new bind.
        let obsolete = try ControlCodec.encode(.gatewayStatus(GatewayStatus(cellularAvailable: false)))
        for delay in [0.25, 1.0] {
            world.enqueue(at: 25 + delay, .macPeerClosed(.bluetooth, oldMac.id))
            world.enqueue(at: 25 + delay, .phonePeerClosed(.bluetooth, oldPhone.id))
            world.enqueue(at: 25 + delay, .toMac(oldControl, obsolete))
        }
        world.advance(to: 27)
        XCTAssertNil(world.failure)
        XCTAssertEqual(world.macEnds[.bluetooth]?.link, current)
        XCTAssertEqual(world.phoneEnds[.bluetooth]?.link, current)
        XCTAssertEqual(world.macDriver.status, .online(.bluetooth))
        XCTAssertEqual(world.phoneDriver.machine.status, .serving(duoMacID, .bluetooth))
    }
    /// Runs one world per seed; reports at most three failures.
    private func runDuo(seeds: Range<UInt64>, options: DuoOptions = DuoOptions(),
                        _ body: (DuoWorld) -> String?) -> DuoStats {
        var total = DuoStats()
        var failures = 0
        for seed in seeds {
            let world = DuoWorld(seed: seed, options: options)
            if let failure = body(world) {
                failures += 1
                if failures <= 3 { XCTFail(failure) }
            }
            total.add(world.stats)
        }
        if failures > 3 { XCTFail("\(failures) of \(seeds.count) scenarios failed; the first three are shown") }
        return total
    }

    /// The default faults: every invariant family on both ends, after every action.
    func testDriversKeepWakesGraceAndPathsInStep() {
        // No Personal Hotspot path exists: data moves over exactly these (CLAUDE.md, D03).
        XCTAssertEqual(Set(TransportKind.allCases), [.bluetooth, .peerWiFi, .usb])
        let stats = runDuo(seeds: 0xD0_0000..<0xD0_0004) { $0.run(steps: 1_500) }
        print("DriverPairSoak default: \(stats.summary)")
        XCTAssertGreaterThan(stats.messages, 1_000, "control messages crossed the codec")
        XCTAssertGreaterThan(stats.binds, 20, "data links bound")
        XCTAssertGreaterThan(stats.bothOnlineChecks, 200, "both ends were online together")
        XCTAssertGreaterThan(stats.graceChecks, 10, "live data ran inside a grace window")
        XCTAssertGreaterThan(stats.reentrantPosts, 20, "the apps posted from inside callbacks")
    }

    /// Refused sends, failures inside sends and opens that fail at once, much more often: the
    /// apps' re-entrant paths and the driver's own loss path (R7).
    func testRefusedSendsAndFailuresInsideEffectsKeepTheAppsInStep() {
        var options = DuoOptions()
        options.macRefusePercent = 6
        options.creditFailurePercent = 3
        options.phoneRefusePercent = 4
        options.openFailPercent = 10
        options.oneSidedBluetoothFailures = true
        let stats = runDuo(seeds: 0xD1_0000..<0xD1_0004, options: options) { $0.run(steps: 1_500) }
        print("DriverPairSoak refusals: \(stats.summary)")
        XCTAssertGreaterThan(stats.refusedSends, 20, "control sends were refused")
        XCTAssertGreaterThan(stats.reentrantPosts, 50, "the apps posted from inside callbacks")
        XCTAssertGreaterThan(stats.binds, 10, "data links bound")
    }

    /// Once faults stop and the user reconnects, both ends come online on one transport within
    /// two minutes and stay there.
    func testBothEndsComeOnlineTogetherOnceFaultsStop() {
        let stats = runDuo(seeds: 0xD2_0000..<0xD2_0004) { $0.runToQuiet(faultSteps: 800, quietSeconds: 300) }
        print("DriverPairSoak convergence: \(stats.summary)")
        XCTAssertGreaterThan(stats.bothOnlineChecks, 200)
    }

    // MARK: Dropping an arm on the active transport keeps its link (found while building this soak)

    /// The gateway armed the transport it already serves, as when a Mac that no longer holds that
    /// path (its BLE data closed without a word to the iPhone, or a link it closed a moment ago)
    /// proposes it again. Before the fix a mode change, a later proposal or a control loss that
    /// dropped the arm also closed the working link in the app, while the machine kept serving it
    /// with nothing left to report it closed. `expireArm` already kept it.
    func testDroppingAnArmOnTheActiveTransportKeepsItsLink() {
        func servingRearmed() -> GatewayMachine {
            var gateway = authenticatedGateway(paired: [duoMacID], client: duoMacID, servingPeerWiFi: true)
            _ = gateway.handle(propose(2, .auto, .peerWiFi), now: 2)
            XCTAssertEqual(gateway.armed, .peerWiFi)
            XCTAssertEqual(gateway.active, .peerWiFi)
            return gateway
        }

        var modeChange = servingRearmed()
        XCTAssertEqual(modeChange.handle(.received(.settings(SessionSettings(mode: .bluetoothOnly))), now: 3), [])
        XCTAssertNil(modeChange.armed)
        XCTAssertEqual(modeChange.active, .peerWiFi)

        var laterProposal = servingRearmed()
        let effects = laterProposal.handle(propose(3, .auto, .bluetooth), now: 3)
        XCTAssertFalse(effects.contains(.closeData(.peerWiFi)))
        XCTAssertEqual(laterProposal.armed, .bluetooth)
        XCTAssertEqual(laterProposal.handle(.dataLinkBound(.bluetooth), now: 4), [.closeData(.peerWiFi)],
                       "the working link closes once its replacement binds")

        var loss = servingRearmed()
        XCTAssertFalse(loss.handle(.controlLost, now: 3).contains(.closeData(.peerWiFi)), "live data keeps its grace window")
        XCTAssertEqual(loss.status, .controlRecovering(duoMacID))
    }

    // MARK: A refused send keeps its pass's closes (found while building this soak)

    /// A driver online on peer Wi-Fi in Auto, through encoded control bytes.
    private func onlineOnPeerWiFi(_ control: FakeControl, _ data: FakeData) -> SessionDriver<FixedRandom> {
        let driver = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5), control: control, data: data,
                                   scheduler: FakeScheduler(), clock: { 0 })
        bringOnline(driver, control)
        return driver
    }

    /// Disconnect while the control queue is full: the goodbye is refused, and before the fix the
    /// rest of the pass, the close of the live path included, was dropped, so the app kept the
    /// path (and its listener) open with no session to close it.
    func testDisconnectClosesThePathEvenWhenTheGoodbyeIsRefused() {
        let control = FakeControl(), data = FakeData()
        let driver = onlineOnPeerWiFi(control, data)
        XCTAssertEqual(driver.status, .online(.peerWiFi))
        XCTAssertEqual(data.log, ["open peerWiFi"])
        control.accepting = false
        driver.post(.userDisconnect)
        XCTAssertEqual(data.log, ["open peerWiFi", "close peerWiFi"])
        XCTAssertEqual(control.log.last, "disconnect")
        XCTAssertEqual(driver.status, .stopped)
    }

    /// USB only with no cable retires peer Wi-Fi. When its settings message is refused, the close
    /// still runs; before the fix the app kept carrying data on peer Wi-Fi, and after the session
    /// re-authenticated nothing ever closed it, against the user's manual choice.
    func testAPathAModeChangeRetiresClosesEvenWhenItsSettingsAreRefused() {
        let control = FakeControl(), data = FakeData()
        let driver = onlineOnPeerWiFi(control, data)
        control.accepting = false
        driver.post(.userSelectMode(.usbOnly))
        XCTAssertEqual(data.log, ["open peerWiFi", "close peerWiFi"])
        XCTAssertNil(driver.machine.active)
        XCTAssertFalse(driver.machine.controlUp, "the refused send is still control loss")
        XCTAssertNotNil(driver.machine.scheduledWake, "with bounded recovery scheduled")
    }
}
