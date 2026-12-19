import Foundation

/// Bluetooth radio and permission state, as CoreBluetooth reports it.
public enum BluetoothAvailability: String, Equatable, Sendable {
    case unknown
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
}

/// Why no data path is available. Every refusal has a visible reason.
public enum OfflineReason: Equatable, Sendable {
    case transportUnavailable(TransportUnavailable)
    case peerRejectedMode(String?)
    case dataPathFailed(TransportKind)
    case controlLost
    case gatewayStopped
    case noCellular
    case cableDetached
}

extension OfflineReason {
    /// Reasons tied to the previous mode; a new user selection gets a fresh attempt.
    var clearsOnModeChange: Bool {
        switch self {
        case .transportUnavailable, .peerRejectedMode, .dataPathFailed, .cableDetached: return true
        case .controlLost, .gatewayStopped, .noCellular: return false
        }
    }
}

/// What the UI shows. Computed from session facts, never stored separately.
public enum SessionStatus: Equatable, Sendable {
    case stopped
    case bluetoothUnavailable(BluetoothAvailability)
    case permissionDenied
    case authenticationRequired
    case connectingControl
    case authenticating
    /// BLE control is up and the peer is authorized, but no data path is ready.
    /// This is never Internet connectivity.
    case controlConnected
    case establishingData(TransportKind)
    case online(TransportKind)
    /// Data is flowing but control is down and being recovered; no changes are allowed.
    case controlRecovering(dataStillFlowing: TransportKind?, attempt: Int)
    case offline(OfflineReason)

    /// True only when an authorized data path is ready and the gateway reports cellular.
    public var hasInternet: Bool {
        switch self {
        case .online: return true
        case .controlRecovering(let flowing, _): return flowing != nil
        default: return false
        }
    }
}

/// Inputs from adapters and the user. Times are monotonic seconds supplied by the caller.
public enum SessionEvent: Equatable, Sendable {
    case userConnect(PeerID)
    case userDisconnect
    case userSelectMode(DataMode)
    case bluetoothChanged(BluetoothAvailability)
    case controlConnected(PeerID)
    /// BLE control dropped, or a requested control connection attempt failed.
    case controlLost
    case peerAuthenticated(PeerID)
    case peerAuthenticationFailed(PeerID)
    case peerRevoked(PeerID)
    case received(ControlMessage)
    case localTransportsChanged(Set<TransportKind>)
    case dataReady(TransportKind)
    case dataFailed(TransportKind)
    case usbAttachment(Bool)
    case policyRecommends(TransportKind)
    case tick
}

/// Requests to adapters. The machine never performs I/O itself.
public enum SessionEffect: Equatable, Sendable {
    case connectControl(PeerID)
    case authenticate(PeerID)
    case send(ControlMessage)
    case openData(TransportKind)
    case closeData(TransportKind)
    case disconnectControl
    case wake(at: TimeInterval)
}

/// How long an accepted data path may take to become ready, per transport (D1.5).
///
/// Both ends use it: the Mac's `SessionMachine` from the gateway's acceptance until the
/// candidate is ready, and the iPhone's `GatewayMachine` from arming until the link binds.
/// A path that misses its deadline counts as a failed setup: the Mac closes it and falls back
/// or retries with the existing bounded backoff; the gateway disarms it and counts it. Without
/// this, a path the gateway armed but never bound (its peer Wi-Fi dialer gave up, a link that
/// stalls mid-handshake) kept the Mac establishing data until control was lost or the mode
/// changed. Every value is bounded: `seconds(for:)` clamps to `minimum...maximum`, and a
/// value that is not finite counts as `maximum`, so no configuration waits forever.
///
/// The defaults are hypotheses to calibrate in the W2 trials. Peer Wi-Fi and USB get 20 s,
/// above the 10 s default ready deadline of a data link's own handshake (D20) and the Mac
/// listener's 6 s per handshake, so a link's own, more specific failure normally arrives first.
/// The iPhone dialer's 30 s search (`PeerCandidateConfiguration.deadline`) is cut to this bound
/// when the gateway disarms. BLE gets 15 s: shorter, because in Auto it is the fallback and runs
/// over a radio link that is already up, but still above that 10 s handshake default.
public struct DataSetupDeadlines: Equatable, Sendable {
    public static let minimum: TimeInterval = 1
    public static let maximum: TimeInterval = 300

    public var peerWiFi: TimeInterval
    public var usb: TimeInterval
    public var bluetooth: TimeInterval

    public init(peerWiFi: TimeInterval = 20, usb: TimeInterval = 20, bluetooth: TimeInterval = 15) {
        self.peerWiFi = peerWiFi
        self.usb = usb
        self.bluetooth = bluetooth
    }

    /// The deadline for `kind`, clamped to `minimum...maximum`.
    public func seconds(for kind: TransportKind) -> TimeInterval {
        let value: TimeInterval
        switch kind {
        case .peerWiFi: value = peerWiFi
        case .usb: value = usb
        case .bluetooth: value = bluetooth
        }
        return Deadline.clamped(value, to: Self.minimum...Self.maximum)
    }
}

/// How long either end waits for the other over BLE control (D1.6).
///
/// - `authentication`: from a BLE control connection to an authenticated peer. A peer that
///   accepts the connection but never answers the Noise handshake (a stranger's iPhone, a
///   stalled peripheral, a service withdrawn without a callback) would otherwise hold the link
///   indefinitely. The Mac handles a miss as control loss: it disconnects and recovers within
///   the bounded budget, which a miss counts against, and the grace window keeps running from
///   the first loss (D19). The iPhone disconnects the link (`GatewayMachine`).
/// - `proposalAnswer`: from sending a mode proposal until its decision. A proposal never
///   answered (a lost control message, a gateway that did not take the peer) would otherwise
///   stay pending and block every later proposal. A miss drops it as unanswered: a working path
///   the mode allows is kept and Auto backs off (`TransportCoordinator`); otherwise the next
///   allowed transport is proposed or a bounded data retry follows, as after a rejection. A
///   decision that arrives later matches no pending proposal and is ignored.
///
/// Both default to 10 s, hypotheses for the W2 trials: a Noise KK handshake and a decision are
/// one BLE round trip each. Every value is bounded: the `...Seconds` accessors clamp to
/// `minimum...maximum`, and a value that is not finite counts as `maximum`.
public struct ControlDeadlines: Equatable, Sendable {
    public static let minimum: TimeInterval = 1
    public static let maximum: TimeInterval = 120

    public var authentication: TimeInterval
    public var proposalAnswer: TimeInterval

    public init(authentication: TimeInterval = 10, proposalAnswer: TimeInterval = 10) {
        self.authentication = authentication
        self.proposalAnswer = proposalAnswer
    }

    /// The authentication deadline, clamped to `minimum...maximum`.
    public var authenticationSeconds: TimeInterval { Self.clamped(authentication) }

    /// The proposal answer deadline, clamped to `minimum...maximum`.
    public var proposalAnswerSeconds: TimeInterval { Self.clamped(proposalAnswer) }

    static func clamped(_ value: TimeInterval) -> TimeInterval {
        Deadline.clamped(value, to: minimum...maximum)
    }
}

/// Which control-plane wait missed its deadline (D1.6), for traces and adapters.
public enum ControlTimeout: String, Equatable, Sendable {
    case authentication
    case proposalAnswer
}

public struct SessionConfiguration: Equatable, Sendable {
    /// How long already-established data may keep flowing after BLE control is lost.
    /// New streams, mode changes and new data paths are refused during this window.
    public var controlLossGrace: TimeInterval = 30
    public var controlRecoveryMinimum: TimeInterval = 1
    public var controlRecoveryMaximum: TimeInterval = 30
    public var controlRecoveryAttempts: Int = 6
    public var dataRetryMinimum: TimeInterval = 1
    public var dataRetryMaximum: TimeInterval = 60
    public var dataRetryAttempts: Int = 8
    /// D1.5: a candidate data path not ready within its deadline counts as failed.
    public var dataSetupDeadlines = DataSetupDeadlines()
    /// D1.6: the authentication and proposal answer deadlines on BLE control.
    public var controlDeadlines = ControlDeadlines()
    /// W2.3 recovery switches (docs/RECOVERY.md). The default is the control: every switch
    /// off, and the machine's effects are exactly those it had before the switches existed,
    /// apart from wakes: every configuration has the D1.5 setup and D1.6 authentication and
    /// proposal answer deadlines, and since P2.2 one coalesced wake for the earliest deadline.
    public var recovery: RecoverySettings = .control
    public init() {}
}

/// The client side of one Topspot session (Mac now, iPad later).
///
/// Invariants enforced here, independent of any radio:
/// - No data path opens or becomes active without BLE control, peer authentication
///   and a mode the gateway accepted. A cable or Wi-Fi link alone authorizes nothing.
/// - Mode changes are proposed over control and applied only after acceptance.
/// - A failed candidate path never tears down a working active path the mode allows; a path the
///   mode no longer allows stays only while its replacement is negotiated.
/// - Live data without authenticated control stops after `controlLossGrace`, measured from the
///   first loss until the peer authenticates again; a bare reconnection does not extend it.
/// - A candidate data path is ready within `configuration.dataSetupDeadlines` of the gateway's
///   acceptance, or it is closed and handled as a failed setup (fallback, bounded retry).
/// - A connected control link authenticates within `configuration.controlDeadlines`, or it is
///   disconnected and handled as control loss (D1.6); a proposal is answered within its
///   deadline, or it is dropped as unanswered. Nothing waits on the peer without a bound.
/// - USB is used only under `.usbOnly`, never because a cable is attached.
/// - `userDisconnect` ends the session; nothing reconnects until `userConnect`.
/// - Every deadline is met by one coalesced wake (P2.2): after each event the machine requests
///   at most one `.wake(at:)`, for `nextDeadline`, and only when it differs from the wake already
///   requested. `tick` acts on every deadline that is due and does nothing when none is.
public struct SessionMachine<Random: RandomSource> {
    public private(set) var pairedPeers: Set<PeerID>
    public private(set) var mode: DataMode
    public private(set) var localTransports: Set<TransportKind>
    public let configuration: SessionConfiguration

    public private(set) var target: PeerID?
    public private(set) var bluetooth: BluetoothAvailability = .unknown
    public private(set) var controlUp = false {
        didSet { if !controlUp { authenticationDeadline = nil } }
    }
    public private(set) var controlConnecting = false
    public private(set) var authorized = false
    public private(set) var peerTransports: Set<TransportKind>?
    /// Optional control features the authenticated peer advertised with its transports.
    public private(set) var peerFeatures: ControlFeatures?
    public private(set) var pendingProposal: ModeProposal? = nil {
        didSet { if pendingProposal == nil { proposalDeadline = nil } }
    }
    /// When the connected control link counts as failed if the peer has not authenticated
    /// (D1.6); nil unless control is up and not yet authenticated.
    public private(set) var authenticationDeadline: TimeInterval?
    /// When the pending proposal is dropped as unanswered (D1.6); nil without one.
    public private(set) var proposalDeadline: TimeInterval?
    /// Control links dropped because the peer did not authenticate in time, in this machine's lifetime.
    public private(set) var authenticationTimeouts = 0
    /// Proposals dropped because the gateway did not answer in time, in this machine's lifetime.
    public private(set) var proposalTimeouts = 0
    /// The transport of the most recent unanswered proposal, for the coordinator and traces.
    public private(set) var lastProposalTimeout: TransportKind?
    /// The most recent control-plane deadline missed, for traces.
    public private(set) var lastControlTimeout: ControlTimeout?
    public private(set) var candidate: TransportKind? = nil {
        didSet { if candidate == nil { candidateDeadline = nil } }
    }
    /// When the current candidate counts as failed if it is not ready (D1.5); nil without one.
    public private(set) var candidateDeadline: TimeInterval?
    /// Candidates closed because they missed their setup deadline, in this machine's lifetime.
    public private(set) var dataSetupTimeouts = 0
    /// The transport of the most recent missed setup deadline, for traces.
    public private(set) var lastDataSetupTimeout: TransportKind?
    public private(set) var active: TransportKind?
    public private(set) var cellularAvailable: Bool?
    public private(set) var usbAttached = false
    private var authFailed = false
    private var offline: OfflineReason?
    private var failedInMode: Set<TransportKind> = []
    private var lastUnavailable: TransportUnavailable?
    private var nextProposalID: UInt32 = 1
    private var controlLostAt: TimeInterval?
    private var recoveryBackoff: RetryBackoff
    private var dataBackoff: RetryBackoff
    private var nextRecoveryAt: TimeInterval?
    private var nextDataRetryAt: TimeInterval?
    private var random: Random
    /// W2.3 heartbeat switch: nil unless `configuration.recovery.heartbeat` is set.
    private var heartbeat: ControlHeartbeat?
    /// The peer's capability advert arrived on the current authenticated link.
    private var advertSinceAuthentication = false
    /// W2.3 BLE-triggered reconnection: armed by each authentication, used by the first advert.
    private var reconnectOnAdvert = false
    /// Times the heartbeat declared BLE control lost.
    public private(set) var heartbeatLosses = 0
    /// Heartbeat pings sent in this machine's lifetime.
    public var heartbeatPingsSent: Int { heartbeat?.pingsSent ?? 0 }
    /// The one wake requested for the earliest deadline (P2.2).
    private var wakePlan = WakePlan()

    public init(pairedPeers: Set<PeerID>,
                localTransports: Set<TransportKind>,
                mode: DataMode = .auto,
                configuration: SessionConfiguration = SessionConfiguration(),
                random: Random) {
        self.pairedPeers = pairedPeers
        self.localTransports = localTransports
        self.mode = mode
        self.configuration = configuration
        self.random = random
        self.recoveryBackoff = RetryBackoff(minimum: configuration.controlRecoveryMinimum,
                                            maximum: configuration.controlRecoveryMaximum,
                                            maxAttempts: configuration.controlRecoveryAttempts)
        self.dataBackoff = RetryBackoff(minimum: configuration.dataRetryMinimum,
                                        maximum: configuration.dataRetryMaximum,
                                        maxAttempts: configuration.dataRetryAttempts)
        self.heartbeat = configuration.recovery.heartbeat.map { ControlHeartbeat(interval: $0.seconds) }
    }

    public var isStarted: Bool { target != nil }

    /// True while messages from the peer count: BLE control is up on this session's peer, it is
    /// authenticated, and control is not being recovered. Nothing received otherwise is used.
    public var peerMessagesAccepted: Bool { canNegotiate }

    public var status: SessionStatus {
        guard target != nil else {
            return authFailed ? .authenticationRequired : .stopped
        }
        if bluetooth == .unauthorized { return .permissionDenied }
        if bluetooth != .poweredOn && bluetooth != .unknown && !controlUp {
            if let reason = offline { return .offline(reason) }
            return .bluetoothUnavailable(bluetooth)
        }
        if let reason = offline { return .offline(reason) }
        // The grace window runs until re-authentication; a reconnected link that is still
        // authenticating reports as authenticating.
        if controlLostAt != nil && !controlUp {
            return .controlRecovering(dataStillFlowing: cellularAvailable == false ? nil : active,
                                      attempt: recoveryBackoff.attempts)
        }
        if !controlUp { return .connectingControl }
        if !authorized { return .authenticating }
        if let active = active {
            if cellularAvailable == false { return .offline(.noCellular) }
            return .online(active)
        }
        if let candidate = candidate { return .establishingData(candidate) }
        return .controlConnected
    }

    /// The earliest time a `tick` has work to do, from state alone (P2.2): the heartbeat, the
    /// control-loss grace for live data, a control recovery attempt, the authentication, setup
    /// and proposal answer deadlines, and a data retry, each only while `tick` would act on it.
    /// So a wake at this time always makes progress, and a deadline a tick cannot act on yet
    /// (a recovery while a connection is being attempted) never causes a wake.
    public var nextDeadline: TimeInterval? {
        guard target != nil else { return nil }
        let negotiating = canNegotiate
        let idle = active == nil && candidate == nil && pendingProposal == nil
        let beat: TimeInterval? = negotiating && heartbeat?.isRunning == true ? heartbeat?.nextDue : nil
        let graceEnd: TimeInterval? = active == nil ? nil : controlLostAt.map { $0 + configuration.controlLossGrace }
        let recovery: TimeInterval? = controlUp || controlConnecting ? nil : nextRecoveryAt
        let authentication: TimeInterval? = controlUp && !authorized ? authenticationDeadline : nil
        let setup: TimeInterval? = candidate == nil ? nil : candidateDeadline
        let answer: TimeInterval? = negotiating && pendingProposal != nil ? proposalDeadline : nil
        let retry: TimeInterval? = negotiating && idle ? nextDataRetryAt : nil
        return Deadline.earliest(beat, graceEnd, recovery, authentication, setup, answer, retry)
    }

    /// The wake last requested for `nextDeadline`; nil when nothing is pending.
    public var scheduledWake: TimeInterval? { wakePlan.requested }

    // MARK: - Events

    /// Handles one event. The returned effects end with at most one `.wake(at:)` (P2.2).
    public mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        var effects = apply(event, now: now)
        if let wake = wakePlan.update(earliest: nextDeadline) { effects.append(.wake(at: wake)) }
        return effects
    }

    private mutating func apply(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect] {
        switch event {
        case .userConnect(let peer):
            return userConnect(peer)
        case .userDisconnect:
            return stop()
        case .userSelectMode(let newMode):
            return selectMode(newMode, now: now)
        case .bluetoothChanged(let availability):
            return bluetoothChanged(availability, now: now)
        case .controlConnected(let peer):
            guard peer == target, controlConnecting || !controlUp else { return [] }
            controlUp = true
            controlConnecting = false
            // A BLE connection is not yet a session. The control-loss grace window and the
            // recovery budget keep running until the peer authenticates again, so a link that
            // connects and drops, or never finishes authenticating, cannot extend either (D1.4).
            nextRecoveryAt = nil
            if offline == .controlLost { offline = nil }
            // D1.6: the peer authenticates within its deadline or the link counts as lost.
            authenticationDeadline = now + configuration.controlDeadlines.authenticationSeconds
            return [.authenticate(peer)]
        case .controlLost:
            return controlLost(now: now)
        case .peerAuthenticated(let peer):
            guard peer == target, controlUp, pairedPeers.contains(peer) else { return [] }
            authorized = true
            authenticationDeadline = nil
            controlLostAt = nil
            nextRecoveryAt = nil
            recoveryBackoff.reset()
            advertSinceAuthentication = false
            reconnectOnAdvert = configuration.recovery.bleTriggeredReconnection
            _ = heartbeat?.start(now: now)
            return [.send(.capabilities(CapabilityAdvert(dataTransports: localTransports))),
                    .send(.settings(SessionSettings(mode: mode)))]
        case .peerAuthenticationFailed(let peer):
            guard peer == target else { return [] }
            var effects = teardownAll()
            effects.append(.disconnectControl)
            target = nil
            controlUp = false
            controlConnecting = false
            authFailed = true
            return effects
        case .peerRevoked(let peer):
            pairedPeers.remove(peer)
            guard peer == target else { return [] }
            var effects = teardownAll()
            effects.append(.disconnectControl)
            target = nil
            controlUp = false
            controlConnecting = false
            authFailed = true
            return effects
        case .received(let message):
            return received(message, now: now)
        case .localTransportsChanged(let transports):
            localTransports = transports
            return []
        case .dataReady(let kind):
            return dataReady(kind, now: now)
        case .dataFailed(let kind):
            return dataFailed(kind, now: now)
        case .usbAttachment(let attached):
            usbAttached = attached
            if !attached, active == .usb || candidate == .usb {
                return dataFailed(.usb, now: now)
            }
            // Attachment never selects USB. It only lets an explicit USB-only choice proceed.
            if attached, mode == .usbOnly, canNegotiate, active == nil, candidate == nil, pendingProposal == nil {
                failedInMode = []
                return proposeBest(now: now)
            }
            return []
        case .policyRecommends(let kind):
            guard mode == .auto, canNegotiate, active != nil, active != kind, pendingProposal == nil,
                  candidate == nil, mode.allowedTransports.contains(kind),
                  localTransports.contains(kind), peerTransports?.contains(kind) == true else { return [] }
            return propose(kind, now: now)
        case .tick:
            return tick(now: now)
        }
    }

    // MARK: - Handlers

    private var canNegotiate: Bool { target != nil && controlUp && authorized && controlLostAt == nil }

    private mutating func userConnect(_ peer: PeerID) -> [SessionEffect] {
        guard pairedPeers.contains(peer) else {
            authFailed = true
            return []
        }
        if target == peer { return [] }
        var effects: [SessionEffect] = []
        if target != nil { effects += stop() }
        target = peer
        authFailed = false
        offline = nil
        failedInMode = []
        recoveryBackoff.reset()
        dataBackoff.reset()
        if bluetooth == .poweredOn {
            controlConnecting = true
            effects.append(.connectControl(peer))
        }
        return effects
    }

    private mutating func stop() -> [SessionEffect] {
        guard target != nil else { return [] }
        var effects: [SessionEffect] = []
        if controlUp && authorized { effects.append(.send(.goodbye)) }
        effects += teardownAll()
        if controlUp || controlConnecting { effects.append(.disconnectControl) }
        target = nil
        controlUp = false
        controlConnecting = false
        offline = nil
        return effects
    }

    /// Closes data and clears negotiated state. Leaves `target` alone.
    private mutating func teardownAll() -> [SessionEffect] {
        var effects: [SessionEffect] = []
        if let candidate = candidate { effects.append(.closeData(candidate)) }
        if let active = active, active != candidate { effects.append(.closeData(active)) }
        candidate = nil
        active = nil
        authorized = false
        pendingProposal = nil
        peerTransports = nil
        peerFeatures = nil
        cellularAvailable = nil
        controlLostAt = nil
        nextRecoveryAt = nil
        nextDataRetryAt = nil
        heartbeat?.stop()
        reconnectOnAdvert = false
        return effects
    }

    private mutating func selectMode(_ newMode: DataMode, now: TimeInterval) -> [SessionEffect] {
        guard newMode != mode else { return [] }
        mode = newMode
        failedInMode = []
        dataBackoff.reset()
        nextDataRetryAt = nil
        if let reason = offline, reason.clearsOnModeChange { offline = nil }
        // Stored while control is down; applied only after renegotiation.
        guard canNegotiate else { return [] }
        var effects: [SessionEffect] = [.send(.settings(SessionSettings(mode: mode)))]
        if let pending = pendingProposal, pending.mode != mode { pendingProposal = nil }
        if let candidate = candidate, !mode.allowedTransports.contains(candidate) {
            effects.append(.closeData(candidate))
            self.candidate = nil
        }
        if let active = active, mode.allowedTransports.contains(active) {
            return effects  // keep using the agreed path
        }
        // A path the new mode allows is already coming up: it replaces the active one when
        // ready. Proposing again would open the same transport twice (D1.4).
        if candidate != nil { return effects }
        effects += proposeBest(now: now)
        effects += retireDisallowedActive()
        return effects
    }

    private mutating func bluetoothChanged(_ availability: BluetoothAvailability, now: TimeInterval) -> [SessionEffect] {
        let wasOn = bluetooth == .poweredOn
        bluetooth = availability
        guard target != nil else { return [] }
        if availability == .poweredOn && !wasOn && !controlUp && !controlConnecting {
            controlConnecting = true
            return [.connectControl(target!)]
        }
        if availability != .poweredOn && (controlUp || controlConnecting) {
            return controlLost(now: now)
        }
        return []
    }

    private mutating func controlLost(now: TimeInterval) -> [SessionEffect] {
        guard target != nil, controlUp || controlConnecting else { return [] }
        let wasAuthorized = authorized
        controlUp = false
        controlConnecting = false
        authorized = false
        pendingProposal = nil
        heartbeat?.stop()
        reconnectOnAdvert = false
        var effects: [SessionEffect] = []
        // A path still being negotiated cannot be completed without control.
        if let candidate = candidate {
            effects.append(.closeData(candidate))
            self.candidate = nil
        }
        if (wasAuthorized || active != nil) && controlLostAt == nil { controlLostAt = now }
        effects += scheduleRecovery(now: now)
        return effects
    }

    private mutating func scheduleRecovery(now: TimeInterval) -> [SessionEffect] {
        guard let delay = recoveryBackoff.nextDelay(using: &random) else {
            var effects: [SessionEffect] = []
            if let active = active { effects.append(.closeData(active)) }
            active = nil
            controlLostAt = nil
            nextRecoveryAt = nil
            offline = .controlLost
            return effects
        }
        nextRecoveryAt = now + delay
        return []
    }

    private mutating func received(_ message: ControlMessage, now: TimeInterval) -> [SessionEffect] {
        // Nothing from the peer counts before BLE control is up and authenticated.
        guard canNegotiate else { return [] }
        // Any message from the authenticated peer shows BLE control is alive (W2.3 heartbeat); an
        // answer to a D18 latency probe also stands in for this interval's heartbeat ping (P2.2).
        if case .pong(let pong) = message, pong.id & ControlHeartbeat.identifierBase == 0 {
            heartbeat?.noteProbeAnswer(now: now)
        } else {
            heartbeat?.noteInbound(now: now)
        }
        switch message {
        case .capabilities(let advert):
            advertSinceAuthentication = true
            if heartbeat != nil, advert.protocolVersion != ControlCodec.version || !advert.features.contains(.controlPing) {
                // The peer cannot answer pings: no heartbeat on this link.
                heartbeat?.stop()
            }
            guard advert.protocolVersion == ControlCodec.version else {
                offline = .transportUnavailable(.notSupportedByPeer(mode))
                return []
            }
            peerTransports = advert.dataTransports
            peerFeatures = advert.features
            let reconnect = reconnectOnAdvert
            reconnectOnAdvert = false
            guard candidate == nil, pendingProposal == nil else { return [] }
            if let active = active, mode.allowedTransports.contains(active) { return [] }
            if reconnect {
                // W2.3 BLE-triggered reconnection: this advert, the first after the peer
                // authenticated, restarts data reconnection now. Transports that failed earlier
                // are tried again and a waiting data retry is replaced by this attempt. The data
                // retry budget is not reset, so at most one extra attempt follows each
                // authentication, and the gateway must still accept it.
                failedInMode = []
                nextDataRetryAt = nil
            }
            // First negotiation, or a mode the user changed while control was down.
            return proposeBest(now: now) + retireDisallowedActive()
        case .modeDecision(let decision):
            guard let pending = pendingProposal, pending.id == decision.proposalID else { return [] }
            pendingProposal = nil
            guard pending.mode == mode else { return [] }
            if decision.accepted {
                candidate = pending.transport
                candidateDeadline = now + configuration.dataSetupDeadlines.seconds(for: pending.transport)
                return [.openData(pending.transport)]
            }
            failedInMode.insert(pending.transport)
            if active == nil {
                let next = proposeBest(now: now)
                if next.isEmpty { offline = .peerRejectedMode(decision.reason) }
                return next
            }
            if let active = active, !mode.allowedTransports.contains(active) {
                // The working path stays only while a replacement the mode allows is negotiated.
                let next = proposeBest(now: now)
                if !next.isEmpty { return next }
                let retired = retireDisallowedActive()
                offline = .peerRejectedMode(decision.reason)
                return retired
            }
            return []
        case .gatewayStatus(let gateway):
            cellularAvailable = gateway.cellularAvailable
            return []
        case .goodbye:
            var effects = teardownAll()
            effects.append(.disconnectControl)
            controlUp = false
            offline = .gatewayStopped
            return effects
        case .settings, .proposeMode:
            // Gateways answer; they do not steer a client's mode.
            return []
        case .gatewayDemand, .pong:
            // Demand input, not session state: `TransportCoordinator` takes these into its
            // `DemandMeter`, and only while `peerMessagesAccepted`.
            return []
        case .ping:
            // Only gateways answer pings.
            return []
        }
    }

    private mutating func proposeBest(now: TimeInterval) -> [SessionEffect] {
        guard canNegotiate, let peer = peerTransports else { return [] }
        let excluded = failedInMode.union(active.map { [$0] } ?? [])
        switch TransportResolver.choose(mode: mode, local: localTransports, peer: peer,
                                        usbAttached: usbAttached, excluding: excluded) {
        case .success(let kind):
            offline = nil
            lastUnavailable = nil
            return propose(kind, now: now)
        case .failure(let error):
            lastUnavailable = error.reason
            if active == nil { offline = .transportUnavailable(error.reason) }
            return []
        }
    }

    /// A manual selection is never overridden: if the active path is not allowed by the
    /// current mode and nothing allowed was proposed, stop using it and say why.
    private mutating func retireDisallowedActive() -> [SessionEffect] {
        guard pendingProposal == nil, let current = active, !mode.allowedTransports.contains(current) else { return [] }
        active = nil
        offline = .transportUnavailable(lastUnavailable ?? .notSupportedByPeer(mode))
        return [.closeData(current)]
    }

    private mutating func propose(_ kind: TransportKind, now: TimeInterval) -> [SessionEffect] {
        let proposal = ModeProposal(id: nextProposalID, mode: mode, transport: kind)
        nextProposalID &+= 1
        pendingProposal = proposal
        // D1.6: each proposal gets its own answer deadline, so a stale wake never cuts a later one short.
        proposalDeadline = now + configuration.controlDeadlines.proposalAnswerSeconds
        return [.send(.proposeMode(proposal))]
    }

    private mutating func dataReady(_ kind: TransportKind, now: TimeInterval) -> [SessionEffect] {
        // Only the path the gateway accepted may become active, and only under control.
        guard canNegotiate, candidate == kind else { return [.closeData(kind)] }
        var effects: [SessionEffect] = []
        if let old = active, old != kind { effects.append(.closeData(old)) }  // make before break
        active = kind
        candidate = nil
        failedInMode = []
        dataBackoff.reset()
        nextDataRetryAt = nil
        offline = nil
        return effects
    }

    private mutating func dataFailed(_ kind: TransportKind, now: TimeInterval) -> [SessionEffect] {
        guard target != nil else { return [] }
        if candidate == kind {
            candidate = nil
            failedInMode.insert(kind)
            if let active = active {
                if mode.allowedTransports.contains(active) { return [] }  // keep the working path
                // The working path is one the mode no longer allows (D1.4): it stays only while a
                // replacement is negotiated, otherwise it stops with a reason, as with no path.
                let next = proposeBest(now: now)
                if !next.isEmpty { return next }
                let retired = retireDisallowedActive()
                scheduleDataRetry(after: kind, now: now)
                return retired
            }
            let next = proposeBest(now: now)
            scheduleDataRetry(after: kind, now: now)
            return next
        }
        guard active == kind else { return [] }
        active = nil
        // A hard failure of the working path falls back at once (D03): earlier failed
        // candidates do not block it; promotion pacing belongs to TransportPolicy.
        failedInMode = [kind]
        if kind == .usb && mode == .usbOnly && !usbAttached {
            offline = .cableDetached
            return []
        }
        // A path already being negotiated takes over when ready; a second proposal would
        // replace it or open the same transport twice (D1.4).
        if pendingProposal != nil || candidate != nil { return [] }
        // Hard failure: try the next allowed transport at once (Auto: peer Wi-Fi → BLE).
        let next = proposeBest(now: now)
        if next.isEmpty { scheduleDataRetry(after: kind, now: now) }
        return next
    }

    /// With nothing in flight and no path, shows why and schedules a bounded data retry.
    private mutating func scheduleDataRetry(after kind: TransportKind, now: TimeInterval) {
        guard pendingProposal == nil, candidate == nil, active == nil else { return }
        if offline == nil || offline == .transportUnavailable(.allCandidatesFailed(mode)) {
            offline = .dataPathFailed(kind)
        }
        guard canNegotiate, let delay = dataBackoff.nextDelay(using: &random) else { return }
        nextDataRetryAt = now + delay
    }

    private mutating func tick(now: TimeInterval) -> [SessionEffect] {
        guard let peer = target else { return [] }
        // The heartbeat runs first: if it declares control lost, nothing below may negotiate.
        var effects: [SessionEffect] = heartbeatTick(now: now)
        if let lost = controlLostAt, let active = active, now >= lost + configuration.controlLossGrace {
            // Bounded policy for live traffic without control: close after the grace window.
            effects.append(.closeData(active))
            self.active = nil
        }
        if let due = nextRecoveryAt, now >= due, !controlUp, !controlConnecting {
            nextRecoveryAt = nil
            if bluetooth == .poweredOn {
                controlConnecting = true
                effects.append(.connectControl(peer))
            } else {
                effects += scheduleRecovery(now: now)
            }
        }
        effects += expireAuthentication(now: now)
        effects += expireCandidate(now: now)
        effects += expireProposal(now: now)
        if let due = nextDataRetryAt, now >= due, canNegotiate, active == nil, candidate == nil, pendingProposal == nil {
            nextDataRetryAt = nil
            failedInMode = []
            effects += proposeBest(now: now)
        }
        return effects
    }
}

extension SessionMachine {
    /// D1.5: a candidate that missed its setup deadline is closed and then handled exactly as an
    /// adapter-reported setup failure: a working path the mode allows is kept, otherwise the
    /// next allowed transport is proposed, otherwise a bounded data retry is scheduled.
    private mutating func expireCandidate(now: TimeInterval) -> [SessionEffect] {
        guard let kind = candidate, let deadline = candidateDeadline, now >= deadline else { return [] }
        dataSetupTimeouts += 1
        lastDataSetupTimeout = kind
        return [.closeData(kind)] + dataFailed(kind, now: now)
    }

    /// D1.6: a control link whose peer has not authenticated by its deadline is dropped and
    /// handled exactly as a radio loss: the adapter disconnects, recovery is bounded and this
    /// attempt counts against it, and the grace window for live data keeps running from the
    /// first loss (D19). The adapter can tell this loss apart by `authenticationTimeouts`.
    private mutating func expireAuthentication(now: TimeInterval) -> [SessionEffect] {
        guard target != nil, controlUp, !authorized, let deadline = authenticationDeadline,
              now >= deadline else { return [] }
        authenticationDeadline = nil
        authenticationTimeouts += 1
        lastControlTimeout = .authentication
        return [.disconnectControl] + controlLost(now: now)
    }

    /// D1.6: a proposal not answered by its deadline is dropped as unanswered, and its transport
    /// counts as failed in this mode, as after a rejection: a working path the mode allows is
    /// kept (Auto backs off in `TransportCoordinator`); otherwise the next allowed transport is
    /// proposed, and when none is left a disallowed working path is retired and a bounded data
    /// retry is scheduled. Nothing else changes while a proposal is pending, and a decision
    /// that arrives after this matches no pending proposal and is ignored.
    private mutating func expireProposal(now: TimeInterval) -> [SessionEffect] {
        guard canNegotiate, let pending = pendingProposal, let deadline = proposalDeadline,
              now >= deadline else { return [] }
        pendingProposal = nil
        proposalTimeouts += 1
        lastProposalTimeout = pending.transport
        lastControlTimeout = .proposalAnswer
        guard pending.mode == mode else { return [] }
        failedInMode.insert(pending.transport)
        if let active = active {
            if mode.allowedTransports.contains(active) { return [] }  // keep the working path
            let next = proposeBest(now: now)
            if !next.isEmpty { return next }
            let retired = retireDisallowedActive()
            scheduleDataRetry(after: pending.transport, now: now)
            return retired
        }
        let next = proposeBest(now: now)
        scheduleDataRetry(after: pending.transport, now: now)
        return next
    }

    /// W2.3 heartbeat: a ping when one is due, or control loss after the miss budget. Only
    /// while authenticated BLE control is up; a stopped heartbeat does nothing.
    private mutating func heartbeatTick(now: TimeInterval) -> [SessionEffect] {
        guard canNegotiate, var beat = heartbeat, beat.isRunning else { return [] }
        let mayPing = advertSinceAuthentication && peerFeatures?.contains(.controlPing) == true
        let decision = beat.poll(now: now, mayPing: mayPing)
        heartbeat = beat
        switch decision {
        case .none, .wait:
            return []
        case .send(let ping, _):
            return [.send(.ping(ping))]
        case .controlLost:
            heartbeatLosses += 1
            // Same path as a radio loss: bounded grace for live data, bounded recovery.
            return [.disconnectControl] + controlLost(now: now)
        }
    }
}

public extension SessionMachine where Random == SystemRandomSource {
    init(pairedPeers: Set<PeerID>, localTransports: Set<TransportKind>, mode: DataMode = .auto,
         configuration: SessionConfiguration = SessionConfiguration()) {
        self.init(pairedPeers: pairedPeers, localTransports: localTransports, mode: mode,
                  configuration: configuration, random: SystemRandomSource())
    }
}
