import Foundation

/// W2.3: the recovery switches one build reads, one value per `RecoveryExperiment` variable.
///
/// The default value is the control and reproduces the behaviour before these switches
/// existed exactly; every switch is off unless a debug build sets it (docs/RECOVERY.md).
/// Nothing here can express audio, location, VoIP, a dummy VPN or any other background mode
/// used for something it is not for: each switch only changes when Topspot's own control
/// messages are sent, when an already-declared link is rebuilt, or how a reconnection starts.
///
/// - `heartbeat`: `SessionMachine` sends a sealed BLE control ping at this interval while the
///   session is authenticated and declares control lost after `ControlHeartbeat.defaultMissBudget`
///   silent intervals (`ControlHeartbeat`).
/// - `bleTriggeredReconnection`: `SessionMachine` restarts data reconnection from the first
///   capability advert after each authentication, a BLE control event, instead of waiting
///   for the data-retry timer or giving up on transports that failed before.
/// - `selectiveRediscovery`, `recreateListenerOnConfirmedFailure`: adapter behaviour on the
///   Mac, decided by `controlConnectPlan(hasKnownGateway:)`, `peerWiFiListenerOnOpen(_:)` and
///   `peerWiFiListenerOnClose(_:)` so the app code is a table lookup.
/// - `warmAuthenticatedSession`: a flag only. The security layer has no session resumption yet,
///   so no build can run this variant; the core keeps every authentication rule either way.
public struct RecoverySettings: Codable, Equatable, Hashable, Sendable {
    /// Encoding version. A decoder refuses any other.
    public static let version = 1

    public var heartbeat: RecoveryExperiment.Heartbeat?
    public var recreateListenerOnConfirmedFailure: Bool
    public var selectiveRediscovery: Bool
    public var bleTriggeredReconnection: Bool
    public var warmAuthenticatedSession: Bool

    public init(heartbeat: RecoveryExperiment.Heartbeat? = nil,
                recreateListenerOnConfirmedFailure: Bool = false,
                selectiveRediscovery: Bool = false,
                bleTriggeredReconnection: Bool = false,
                warmAuthenticatedSession: Bool = false) {
        self.heartbeat = heartbeat
        self.recreateListenerOnConfirmedFailure = recreateListenerOnConfirmedFailure
        self.selectiveRediscovery = selectiveRediscovery
        self.bleTriggeredReconnection = bleTriggeredReconnection
        self.warmAuthenticatedSession = warmAuthenticatedSession
    }

    /// The settings a trial's strategy names.
    public init(strategy: RecoveryExperiment.Strategy) {
        self.init(heartbeat: strategy.heartbeat,
                  recreateListenerOnConfirmedFailure: strategy.recreateListenerOnConfirmedFailure,
                  selectiveRediscovery: strategy.selectiveRediscovery,
                  bleTriggeredReconnection: strategy.bleTriggeredReconnection,
                  warmAuthenticatedSession: strategy.warmAuthenticatedSession)
    }

    /// Every switch off: today's behaviour.
    public static let control = RecoverySettings()

    /// The control, then each single-variable variant in `RecoveryExperiment.Strategy.variants` order.
    public static let known: [RecoverySettings] =
        [.control] + RecoveryExperiment.Strategy.variants.map { RecoverySettings(strategy: $0) }

    public var strategy: RecoveryExperiment.Strategy {
        RecoveryExperiment.Strategy(heartbeat: heartbeat,
                                    recreateListenerOnConfirmedFailure: recreateListenerOnConfirmedFailure,
                                    selectiveRediscovery: selectiveRediscovery,
                                    bleTriggeredReconnection: bleTriggeredReconnection,
                                    warmAuthenticatedSession: warmAuthenticatedSession)
    }

    public var isControl: Bool { self == .control }

    /// Stable short label, the strategy token: "control", "hb5", "hb15", "hb30", "hb60",
    /// "listener", "rediscovery", "bleTrigger", "warmSession" (several joined by "+"). It is
    /// recorded in both traces at session start and matches `topspot-trace --variant`.
    public var label: String { strategy.token }

    public var changedVariables: [RecoveryExperiment.Variable] { strategy.changedVariables }

    // MARK: - Validation

    public enum ValidationError: Error, Equatable, Sendable {
        /// A trial changes one variable against the control.
        case changesMoreThanOneVariable([RecoveryExperiment.Variable])
        /// No build implements this switch yet, so it cannot be run (docs/RECOVERY.md).
        case notImplemented(RecoveryExperiment.Variable)
    }

    /// Variables whose switch exists but whose behaviour no build implements yet.
    public static let unimplementedVariables: Set<RecoveryExperiment.Variable> = [.warmAuthenticatedSession]

    public var validationErrors: [ValidationError] {
        var errors: [ValidationError] = []
        let changed = changedVariables
        if changed.count > 1 { errors.append(.changesMoreThanOneVariable(changed)) }
        for variable in changed where Self.unimplementedVariables.contains(variable) {
            errors.append(.notImplemented(variable))
        }
        return errors
    }

    /// True for the control and for each single-variable variant a build can run.
    public var isValid: Bool { validationErrors.isEmpty }

    public func validate() throws {
        if let first = validationErrors.first { throw first }
    }

    /// The known settings with this label, or nil. Combinations are never parsed.
    public init?(label: String) {
        guard let match = Self.known.first(where: { $0.label == label }) else { return nil }
        self = match
    }

    // MARK: - Debug setting

    /// The debug-only `UserDefaults` key both apps read (docs/RECOVERY.md). Release builds
    /// never read it, and it is not a user setting.
    public static let debugSettingKey = "TopspotRecoveryVariant"

    /// The settings a debug value names: a known label that `isValid` accepts. Anything else,
    /// including no value, a combination or an unimplemented variant, is the control, so a
    /// typo can never run an unplanned mix.
    public static func fromDebugSetting(_ value: String?) -> RecoverySettings {
        guard let value, let settings = RecoverySettings(label: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              settings.isValid else { return .control }
        return settings
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case version
        case heartbeatSeconds
        case listener
        case rediscovery
        case bleTrigger
        case warmSession
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.version else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container,
                                                   debugDescription: "unsupported recovery settings version")
        }
        if let seconds = try container.decodeIfPresent(Int.self, forKey: .heartbeatSeconds) {
            guard let heartbeat = RecoveryExperiment.Heartbeat(rawValue: seconds) else {
                throw DecodingError.dataCorruptedError(forKey: .heartbeatSeconds, in: container,
                                                       debugDescription: "heartbeat interval is not a trial value")
            }
            self.heartbeat = heartbeat
        } else {
            self.heartbeat = nil
        }
        recreateListenerOnConfirmedFailure = try container.decodeIfPresent(Bool.self, forKey: .listener) ?? false
        selectiveRediscovery = try container.decodeIfPresent(Bool.self, forKey: .rediscovery) ?? false
        bleTriggeredReconnection = try container.decodeIfPresent(Bool.self, forKey: .bleTrigger) ?? false
        warmAuthenticatedSession = try container.decodeIfPresent(Bool.self, forKey: .warmSession) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encodeIfPresent(heartbeat?.rawValue, forKey: .heartbeatSeconds)
        try container.encode(recreateListenerOnConfirmedFailure, forKey: .listener)
        try container.encode(selectiveRediscovery, forKey: .rediscovery)
        try container.encode(bleTriggeredReconnection, forKey: .bleTrigger)
        try container.encode(warmAuthenticatedSession, forKey: .warmSession)
    }
}

// MARK: - Adapter plans

/// What the Mac's control adapter does for `SessionEffect.connectControl`.
public enum ControlConnectPlan: Equatable, Sendable {
    /// Scan for the Topspot service and connect to the first gateway found (the control).
    case scan
    /// Connect straight to the gateway peripheral that last authenticated in this session,
    /// without scanning; if no link is up after `fallbackAfter` seconds, cancel and scan.
    /// The new link is authenticated from the start as always: the peripheral identifier
    /// proves nothing.
    case reconnectKnown(fallbackAfter: TimeInterval)
}

/// What the Mac does with its peer Wi-Fi listener (`PeerWiFiListener`).
public enum PeerWiFiListenerAction: Equatable, Sendable {
    /// Stop any listener and start a new one, with a new advertisement (the control, on open).
    case start
    /// Keep the running listener and its advertisement; let it accept the next handshake.
    case reuse
    /// Stop the listener (the control, on close).
    case stop
    /// Leave the listener running.
    case keep
}

/// The Mac's view of its peer Wi-Fi listener when a peer Wi-Fi path opens or closes.
public struct PeerWiFiListenerState: Equatable, Sendable {
    /// A listener is running (started, and not stopped after a failure).
    public var running: Bool
    /// The running listener was started for the current authenticated control session.
    public var sameControlSession: Bool
    /// BLE control is up and authenticated (`SessionMachine.peerMessagesAccepted`).
    public var controlAuthenticated: Bool

    public init(running: Bool, sameControlSession: Bool, controlAuthenticated: Bool) {
        self.running = running
        self.sameControlSession = sameControlSession
        self.controlAuthenticated = controlAuthenticated
    }
}

public extension RecoverySettings {
    /// How long a direct reconnection to the known gateway may take before the Mac scans.
    static let knownGatewayFallback: TimeInterval = 10

    /// Selective rediscovery: rebuild only the BLE link that failed instead of restarting
    /// discovery. Off, or with no known gateway, the Mac scans as it does today.
    /// - Parameter hasKnownGateway: the Mac holds the identifier of the peripheral whose
    ///   control link last authenticated as this session's iPhone.
    func controlConnectPlan(hasKnownGateway: Bool) -> ControlConnectPlan {
        guard selectiveRediscovery, hasKnownGateway else { return .scan }
        return .reconnectKnown(fallbackAfter: Self.knownGatewayFallback)
    }

    /// Listener recreation, on `openData(.peerWiFi)`. Off: always a new listener (today).
    /// On: a listener already running for this authenticated control session is reused, so its
    /// advertisement stays the same; anything else starts a new one.
    func peerWiFiListenerOnOpen(_ state: PeerWiFiListenerState) -> PeerWiFiListenerAction {
        keepsListener(state) ? .reuse : .start
    }

    /// Listener recreation, on `closeData(.peerWiFi)`. Off: always stop (today). On: keep the
    /// listener while the same authenticated control session continues; stop it when control
    /// is lost or the session ends, because its advertisement and handshakes are bound to that
    /// session. A listener that reports its own failure is always stopped (a confirmed failure),
    /// and the next open starts a new one.
    func peerWiFiListenerOnClose(_ state: PeerWiFiListenerState) -> PeerWiFiListenerAction {
        keepsListener(state) ? .keep : .stop
    }

    /// Listener recreation is on and a listener runs for this authenticated control session.
    private func keepsListener(_ state: PeerWiFiListenerState) -> Bool {
        recreateListenerOnConfirmedFailure && state.running && state.sameControlSession && state.controlAuthenticated
    }
}

public extension RecoveryExperiment {
    /// The switch values for this trial.
    var settings: RecoverySettings { RecoverySettings(strategy: strategy) }
}
