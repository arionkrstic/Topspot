import Foundation

/// Inputs to the iPhone gateway for one client link. Times are monotonic seconds.
public enum GatewayEvent: Equatable, Sendable {
    case userStart
    case userStop
    case background
    case foreground
    case controlConnected
    case controlLost
    /// The session layer proved this client holds a pairing (S1).
    case clientAuthenticated(PeerID)
    case clientRevoked(PeerID)
    /// A pairing completed on this gateway (both users confirmed the code).
    case clientPaired(PeerID)
    case received(ControlMessage)
    case localTransportsChanged(Set<TransportKind>)
    case usbAttachment(Bool)
    case cellularChanged(Bool)
    /// A data link arrived and was bound to this authenticated session (S1).
    case dataLinkBound(TransportKind)
    case dataLinkClosed(TransportKind)
    /// The gateway's demand counters for the current client, about once a second (D16). A
    /// report goes to the client only when it is authenticated on this control link and
    /// advertised `ControlFeatures.gatewayDemand`.
    case demandSampled(GatewayDemandReading)
    /// A pairing exchange started (true) or ended (false) on the current control link. While
    /// one runs, the authentication deadline (D1.6) is suspended: pairing waits for both users
    /// to compare a code, under its own bounded timeouts. When it ends on a link that is still
    /// up and unauthenticated, that link gets a full authentication deadline from then. An
    /// end with no pairing running changes nothing. Pairing attempts are limited by the app's
    /// pairing window, so this cannot hold a link without bound.
    case pairingInProgress(Bool)
    case tick
}

public enum GatewayEffect: Equatable, Sendable {
    case startAdvertising
    case stopAdvertising
    case send(ControlMessage)
    /// Prepare to accept exactly this data path for the authenticated client.
    case armData(TransportKind)
    case closeData(TransportKind)
    case disconnectControl
    case wake(at: TimeInterval)
}

public enum GatewaySessionStatus: Equatable, Sendable {
    case stopped
    case waitingForClient
    case authenticating
    case clientConnected(PeerID)
    case serving(PeerID, TransportKind)
    case controlRecovering(PeerID)
}

/// The iPhone side of one client session. It answers proposals over BLE control and
/// accepts a data path only after the client is authenticated and the path was agreed.
/// An armed path that does not bind within its setup deadline (D1.5) is disarmed: the
/// gateway closes it (`closeData`, which stops the dialer or listener) and counts it in
/// `dataSetupTimeouts`, so nothing waits forever for a link that never arrives.
/// A control link whose client has not authenticated within `controlDeadlines.authentication`
/// (D1.6) is disconnected and handled as a control loss, and counted in
/// `authenticationTimeouts`, so a central that connects and never finishes the Noise
/// handshake cannot hold the gateway; a pairing exchange suspends this deadline.
/// Every deadline is met by one coalesced wake (P2.2): after each event the machine requests at
/// most one `.wake(at:)`, for `nextDeadline`, and only when it differs from the wake already
/// requested; `tick` does nothing when no deadline is due.
public struct GatewayMachine: Sendable {
    public private(set) var pairedClients: Set<PeerID>
    public private(set) var localTransports: Set<TransportKind>
    public private(set) var running = false
    /// Every change of control link state (up, lost or dropped) starts unauthenticated and
    /// forgets what the previous link learned about its client.
    public private(set) var controlUp = false {
        didSet {
            servingAtBackground = false
            authenticated = false
            clientFeatures = []
            armedProposalID = nil
            activeProposalID = nil
            demand.reset()
            lastPongAt = nil
            if !controlUp { authenticationDeadline = nil }
        }
    }
    /// When the current control link is disconnected if its client has not authenticated
    /// (D1.6); nil unless control is up and not yet authenticated.
    public private(set) var authenticationDeadline: TimeInterval?
    /// Control links disconnected because the client did not authenticate in time, in this
    /// machine's lifetime.
    public private(set) var authenticationTimeouts = 0
    /// A pairing exchange holds the current control link (`GatewayEvent.pairingInProgress`).
    public private(set) var pairingInProgress = false
    public let controlDeadlines: ControlDeadlines
    public private(set) var client: PeerID?
    public private(set) var armed: TransportKind? = nil {
        didSet { if armed == nil { armedDeadline = nil; armedProposalID = nil } }
    }
    /// When the armed path is disarmed if it has not bound (D1.5); nil when nothing is armed.
    public private(set) var armedDeadline: TimeInterval?
    /// Armed paths disarmed because they did not bind in time, in this machine's lifetime.
    public private(set) var dataSetupTimeouts = 0
    /// The transport of the most recent missed setup deadline, for the gateway's trace.
    public private(set) var lastDataSetupTimeout: TransportKind?
    public let dataSetupDeadlines: DataSetupDeadlines
    public private(set) var active: TransportKind? {
        didSet { if active == nil { activeProposalID = nil } }
    }
    private var armedProposalID: UInt32?
    private var activeProposalID: UInt32?
    public private(set) var cellularAvailable = false
    public private(set) var usbAttached = false
    public let controlLossGrace: TimeInterval
    /// Control features the client on the current control link advertised; empty until its
    /// capabilities arrive after authentication.
    public private(set) var clientFeatures: ControlFeatures = []
    /// Pings closer together than this are not answered, so a client cannot make the gateway
    /// spend BLE airtime on replies. The client probes every few seconds at most.
    public let minimumPingSpacing: TimeInterval = 1
    private var controlLostAt: TimeInterval?
    private var demand: GatewayDemand
    private var lastPongAt: TimeInterval?
    /// True only once the client on the current control link has authenticated. A control
    /// link that reconnects during the grace window inherits nothing until it authenticates
    /// again, so neither its messages nor a data link count before then.
    private var authenticated = false
    /// Scoped to this control link, never inherited by a reconnect, even from the same Mac.
    private var servingAtBackground = false
    /// The one wake requested for the earliest deadline (P2.2).
    private var wakePlan = WakePlan()

    public init(pairedClients: Set<PeerID>, localTransports: Set<TransportKind>, controlLossGrace: TimeInterval = 30,
                demand: GatewayDemandConfiguration = GatewayDemandConfiguration(),
                dataSetupDeadlines: DataSetupDeadlines = DataSetupDeadlines(),
                controlDeadlines: ControlDeadlines = ControlDeadlines()) {
        self.pairedClients = pairedClients
        self.localTransports = localTransports
        self.controlLossGrace = controlLossGrace
        self.dataSetupDeadlines = dataSetupDeadlines
        self.controlDeadlines = controlDeadlines
        self.demand = GatewayDemand(configuration: demand)
    }

    /// Counters are aggregate. Once any new connection opens we cannot prove
    /// that progress comes from a transfer that existed at background entry.
    public func canFinishTransfer(openConnections: Int, newConnections: Int, progressing: Bool) -> Bool {
        acceptsClientMessages && active != nil && cellularAvailable && progressing
            && newConnections == 0 && openConnections > 0
    }

    public var status: GatewaySessionStatus {
        guard running else { return .stopped }
        if let client, controlLostAt != nil { return .controlRecovering(client) }
        guard controlUp else { return .waitingForClient }
        guard let client else { return .authenticating }
        if let active { return .serving(client, active) }
        return .clientConnected(client)
    }

    /// The earliest time a `tick` has work to do, from state alone (P2.2): the armed path's
    /// setup deadline, the authentication deadline unless a pairing exchange holds the link, and
    /// the end of the control-loss grace window.
    public var nextDeadline: TimeInterval? {
        let waiting = running && controlUp && !authenticated && !pairingInProgress
        // `armedDeadline` is nil whenever nothing is armed (`armed`'s `didSet`).
        return Deadline.earliest(armedDeadline, waiting ? authenticationDeadline : nil,
                                 controlLostAt.map { $0 + controlLossGrace })
    }

    /// The wake last requested for `nextDeadline`; nil when nothing is pending.
    public var scheduledWake: TimeInterval? { wakePlan.requested }

    /// How often the app should sample demand now (P2.2): `GatewayDemand`'s recommendation while
    /// reports go to an authenticated client that asked for them, otherwise its idle interval,
    /// because no report can be sent. The app may sample faster for its own display.
    public var recommendedSampleInterval: TimeInterval {
        reportsDemand ? demand.recommendedInterval : demand.configuration.idleInterval
    }

    /// Handles one event. The returned effects end with at most one `.wake(at:)` (P2.2).
    public mutating func handle(_ event: GatewayEvent, now: TimeInterval) -> [GatewayEffect] {
        var effects = apply(event, now: now)
        if let wake = wakePlan.update(earliest: nextDeadline) { effects.append(.wake(at: wake)) }
        return effects
    }

    private mutating func apply(_ event: GatewayEvent, now: TimeInterval) -> [GatewayEffect] {
        switch event {
        case .background:
            servingAtBackground = acceptsClientMessages && active != nil
            return []
        case .foreground:
            guard running else { return [] }
            defer { servingAtBackground = false }
            // Suspended timers may not have fired. Respect the original deadlines.
            var effects = apply(.tick, now: now)
            if !controlUp {
                effects.append(.startAdvertising)
            } else if servingAtBackground, active == nil, armed == nil, !pairingInProgress {
                // Data vanished with no replacement pending. Reset this stranded BLE
                // session for fresh authentication; goodbye would tell the Mac we stopped.
                effects += dropClient()
            }
            return effects
        case .userStart:
            guard !running else { return [] }
            running = true
            return [.startAdvertising]
        case .userStop:
            guard running else { return [] }
            defer { running = false }
            let goodbye: [GatewayEffect] = acceptsClientMessages ? [.send(.goodbye)] : []
            return goodbye + dropClient() + [.stopAdvertising]
        case .controlConnected:
            guard running else { return [.disconnectControl] }
            // D31: a new link while one is up means the old one is gone, even if its loss has not
            // been reported yet (iOS may deliver a new subscription first). Handle it as that
            // loss, exactly like `controlLost`: an arm closes, a pairing hold ends, and live data
            // keeps only the grace window from the first loss (D19). Otherwise the old client's
            // data kept flowing unauthenticated for the authentication deadline plus the grace.
            let effects = controlUp ? loseControl(now: now) : []
            controlUp = true
            // D1.6: the client authenticates within its deadline or the link is disconnected.
            authenticationDeadline = now + controlDeadlines.authenticationSeconds
            return effects
        case .controlLost:
            return loseControl(now: now)
        case .clientAuthenticated(let peer):
            guard running, controlUp, pairedClients.contains(peer) else { return [] }
            // A different client cannot inherit another client's live data.
            if let previous = client, previous != peer { return dropClient() }
            client = peer
            authenticated = true
            authenticationDeadline = nil
            controlLostAt = nil
            return [.send(.capabilities(CapabilityAdvert(dataTransports: localTransports))),
                    .send(.gatewayStatus(GatewayStatus(cellularAvailable: cellularAvailable)))]
        case .clientRevoked(let peer):
            pairedClients.remove(peer)
            return peer == client ? dropClient() : []
        case .clientPaired(let peer):
            pairedClients.insert(peer)
            return []
        case .received(let message):
            return received(message, now: now)
        case .localTransportsChanged(let transports):
            localTransports = transports
            // The retained client during grace is not proof on the new control link.
            // Local loss still takes effect while control is absent or being authenticated.
            let publish: [GatewayEffect] = acceptsClientMessages
                ? [.send(.capabilities(CapabilityAdvert(dataTransports: transports)))] : []
            return publish + retireData { !transports.contains($0) }
        case .usbAttachment(let attached):
            usbAttached = attached
            guard !attached else { return [] }
            return retireData { $0 == .usb }
        case .cellularChanged(let available):
            guard available != cellularAvailable else { return [] }
            cellularAvailable = available
            guard acceptsClientMessages else { return [] }
            return [.send(.gatewayStatus(GatewayStatus(cellularAvailable: available)))]
        case .dataLinkBound(let kind):
            guard controlUp, authenticated, client != nil, armed == kind else { return [.closeData(kind)] }
            // An already-due wake need not have run yet. Use the same arm expiry
            // as tick, including retaining an incumbent rather than promoting late.
            if let deadline = armedDeadline, now >= deadline { return expireArm(now: now) }
            var effects: [GatewayEffect] = []
            if let old = active, old != kind { effects.append(.closeData(old)) }
            active = kind
            activeProposalID = armedProposalID
            armed = nil
            return effects
        case .dataLinkClosed(let kind):
            // The Mac need not wait for a separate TCP failure. Same-kind re-arms
            // share a physical slot; do not guess which proposal closed in that case.
            let notice: UInt32? = kind == .peerWiFi && active == kind && armed != kind
                && acceptsClientMessages && clientFeatures.contains(.peerLossNotice)
                ? activeProposalID : nil
            if active == kind { active = nil }
            if armed == kind { armed = nil }
            if let notice {
                return [.send(.gatewayStatus(GatewayStatus(cellularAvailable: cellularAvailable,
                                                           lostPeerProposalID: notice)))]
            }
            return []
        case .demandSampled(let reading):
            guard reportsDemand else { demand.reset(); return [] }
            return demand.next(reading).map { [GatewayEffect.send(.gatewayDemand($0))] } ?? []
        case .pairingInProgress(let inProgress):
            let wasPairing = pairingInProgress
            pairingInProgress = inProgress
            // Only the end of a pairing that was running restarts the deadline, so a stray end
            // (an abort with no exchange) cannot extend an unauthenticated link.
            guard wasPairing, !inProgress, running, controlUp, !authenticated else { return [] }
            authenticationDeadline = now + controlDeadlines.authenticationSeconds
            return []
        case .tick:
            let effects = expireArm(now: now) + expireAuthentication(now: now)
            guard let lost = controlLostAt, now >= lost + controlLossGrace else { return effects }
            controlLostAt = nil
            client = nil
            return effects + closeAll()
        }
    }

    private mutating func received(_ message: ControlMessage, now: TimeInterval) -> [GatewayEffect] {
        guard acceptsClientMessages else { return [] }
        switch message {
        case .capabilities(let advert):
            clientFeatures = advert.features
            return []
        case .ping(let ping):
            if let last = lastPongAt, now >= last, now - last < minimumPingSpacing { return [] }
            lastPongAt = now
            return [.send(.pong(ping))]
        case .settings(let settings):
            // A path armed for an earlier mode is no longer wanted; the client closes its side
            // too. Without this a USB arm outlived USB only until another proposal (D1.4).
            if let armed, !settings.mode.allowedTransports.contains(armed) { return disarm() }
            return []
        case .proposeMode(let proposal):
            if let reason = refusal(for: proposal) {
                return [.send(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: false, reason: reason)))]
            }
            var effects: [GatewayEffect] = []
            if let previous = armed, previous != proposal.transport { effects += disarm() }
            armed = proposal.transport
            armedProposalID = proposal.id
            // Each accepted proposal starts its own deadline, so a re-armed path gets a fresh one.
            armedDeadline = now + dataSetupDeadlines.seconds(for: proposal.transport)
            return effects + [.armData(proposal.transport),
                              .send(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true)))]
        case .goodbye:
            return dropClient()
        case .modeDecision, .gatewayStatus, .gatewayDemand, .pong:
            // Client-bound messages; a client does not send them.
            return []
        }
    }

    /// D1.5: an armed path that has not bound by its deadline is disarmed and counted. Its
    /// dialer or listener is closed, unless the same transport is already the active link
    /// (a client that proposed the active transport again), which keeps carrying data.
    private mutating func expireArm(now: TimeInterval) -> [GatewayEffect] {
        guard let kind = armed, let deadline = armedDeadline, now >= deadline else { return [] }
        dataSetupTimeouts += 1
        lastDataSetupTimeout = kind
        return disarm()
    }

    /// Drops the arm. Its dialer or listener closes, unless the armed transport is the active
    /// link (a client that proposed the active transport again, which happens when the ends
    /// disagree on the active path): closing it ended the working link in the app while the
    /// machine kept serving it, with nothing left to report it closed. `expireArm` already kept
    /// it; a mode change, a later proposal and a control loss now do too (DriverPairSoakTests).
    private mutating func disarm() -> [GatewayEffect] {
        guard let kind = armed else { return [] }
        armed = nil
        return kind == active ? [] : [.closeData(kind)]
    }

    /// The control link is gone, or given up on: a pairing hold ends, an armed path closes, and
    /// live data keeps the bounded grace window, which runs from the first loss.
    private mutating func loseControl(now: TimeInterval) -> [GatewayEffect] {
        pairingInProgress = false
        controlUp = false
        let effects = disarm()
        if active != nil {
            // The window runs from the first loss: a control link that connects and drops
            // again without authenticating does not extend it (D1.4).
            controlLostAt = controlLostAt ?? now
        } else {
            client = nil
        }
        return effects
    }

    /// D1.6: a control link whose client has not authenticated by its deadline is disconnected
    /// and handled as a control loss, unless a pairing exchange holds it. The adapter drops the
    /// link on `disconnectControl`; the machine does not wait for its loss callback.
    private mutating func expireAuthentication(now: TimeInterval) -> [GatewayEffect] {
        guard let deadline = authenticationDeadline, now >= deadline, running, controlUp, !authenticated,
              !pairingInProgress else { return [] }
        authenticationDeadline = nil
        authenticationTimeouts += 1
        return [.disconnectControl] + loseControl(now: now)
    }

    /// Messages count only from the authenticated client on the current control link.
    private var acceptsClientMessages: Bool { running && controlUp && authenticated && client != nil }

    /// Demand reports go only to an authenticated client that advertised them.
    private var reportsDemand: Bool { acceptsClientMessages && clientFeatures.contains(.gatewayDemand) }

    /// Ends the client's session: data closes, the control link is dropped and nothing it
    /// established is kept, so no later link inherits it.
    private mutating func dropClient() -> [GatewayEffect] {
        var effects = closeAll()
        if controlUp { effects.append(.disconnectControl) }
        controlUp = false
        client = nil
        return effects
    }

    private func refusal(for proposal: ModeProposal) -> String? {
        if !proposal.mode.allowedTransports.contains(proposal.transport) { return "transport not allowed by mode" }
        if !localTransports.contains(proposal.transport) { return "transport unavailable on gateway" }
        if proposal.transport == .usb && !usbAttached { return "no cable" }
        return nil
    }

    /// Local path loss is authoritative even without control. A same-kind re-arm and
    /// live link occupy the same physical slot; retire both roles but close it only once.
    private mutating func retireData(where matches: (TransportKind) -> Bool) -> [GatewayEffect] {
        let retiredArm = armed.flatMap { matches($0) ? $0 : nil }
        var effects: [GatewayEffect] = []
        if let retiredArm { effects.append(.closeData(retiredArm)); armed = nil }
        if let active, matches(active) {
            if active != retiredArm { effects.append(.closeData(active)) }
            self.active = nil
        }
        return effects
    }

    private mutating func closeAll() -> [GatewayEffect] {
        controlLostAt = nil
        return retireData { _ in true }
    }
}
