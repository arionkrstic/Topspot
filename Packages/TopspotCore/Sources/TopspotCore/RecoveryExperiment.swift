import Foundation

/// W2.1: one locked-screen recovery trial, described as data so the trial matrix is
/// fixed before any device run and every variant changes exactly one variable against
/// the control under the same lifecycle (evidence/README.md, steps 4 and 5).
///
/// Only permitted mechanisms can be expressed. There is deliberately no field for audio,
/// location, VoIP, a dummy VPN or any other background mode used for something it is not
/// for; a variant that would need one cannot be written here.
///
/// W2.3: each variable has a switch in `RecoverySettings` (`experiment.settings`), off by
/// default, which one debug build reads at launch; docs/RECOVERY.md says what each changes.
public struct RecoveryExperiment: Equatable, Hashable, Sendable {
    /// Extra heartbeat: a sealed BLE control ping at this interval while authenticated, with
    /// silence declared as control loss after a bounded number of intervals (`ControlHeartbeat`).
    /// The control sends none.
    public enum Heartbeat: Int, CaseIterable, Equatable, Hashable, Sendable {
        case every5s = 5
        case every15s = 15
        case every30s = 30
        case every60s = 60

        public var seconds: TimeInterval { TimeInterval(rawValue) }
    }

    /// The single factor a variant changes.
    public enum Variable: String, CaseIterable, Equatable, Hashable, Sendable {
        case heartbeat
        /// Recreate the peer Wi-Fi listener only after a failure is confirmed.
        case listenerRecreation
        /// Rediscover only the failed path instead of restarting discovery.
        case selectiveRediscovery
        /// Start data reconnection from a BLE control event. Tests whether that event
        /// permits the reconnect; it is not assumed to.
        case bleTriggeredReconnection
        /// Keep the authenticated session keys so reconnection skips a full handshake.
        case warmAuthenticatedSession
    }

    /// Phone lifecycle during the trial.
    public enum Lifecycle: String, CaseIterable, Equatable, Hashable, Sendable {
        case foreground
        case background
        /// Genuinely locked by the side button, screen off, no traffic beyond the probes.
        case lockIdle
        case lockSustainedTraffic
        case lockBursts
    }

    /// The recovery settings for one trial. The default value is the control.
    public struct Strategy: Equatable, Hashable, Sendable {
        public var heartbeat: Heartbeat?
        public var recreateListenerOnConfirmedFailure: Bool
        public var selectiveRediscovery: Bool
        public var bleTriggeredReconnection: Bool
        public var warmAuthenticatedSession: Bool

        public init(heartbeat: Heartbeat? = nil,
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

        /// No extra heartbeat and none of the recovery changes.
        public static let control = Strategy()

        /// Variables that differ from the control, in `Variable.allCases` order.
        public var changedVariables: [Variable] {
            var changed: [Variable] = []
            if heartbeat != nil { changed.append(.heartbeat) }
            if recreateListenerOnConfirmedFailure { changed.append(.listenerRecreation) }
            if selectiveRediscovery { changed.append(.selectiveRediscovery) }
            if bleTriggeredReconnection { changed.append(.bleTriggeredReconnection) }
            if warmAuthenticatedSession { changed.append(.warmAuthenticatedSession) }
            return changed
        }

        /// Short, stable token for file names: "control", "hb15", "listener", or several joined by "+".
        public var token: String {
            var parts: [String] = []
            if let heartbeat = heartbeat { parts.append("hb\(heartbeat.rawValue)") }
            if recreateListenerOnConfirmedFailure { parts.append("listener") }
            if selectiveRediscovery { parts.append("rediscovery") }
            if bleTriggeredReconnection { parts.append("bleTrigger") }
            if warmAuthenticatedSession { parts.append("warmSession") }
            return parts.isEmpty ? "control" : parts.joined(separator: "+")
        }

        /// The single-variable variants in the order the trial protocol compares them:
        /// heartbeat 5, 15, 30 and 60 s, then listener recreation, selective
        /// rediscovery, BLE-triggered reconnection and a warm authenticated session.
        public static let variants: [Strategy] =
            Heartbeat.allCases.map { Strategy(heartbeat: $0) } + [
                Strategy(recreateListenerOnConfirmedFailure: true),
                Strategy(selectiveRediscovery: true),
                Strategy(bleTriggeredReconnection: true),
                Strategy(warmAuthenticatedSession: true),
            ]
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case changesMoreThanOneVariable([Variable])
        case nonPositiveDuration
        case durationExceedsLimit
    }

    /// Thirty minutes: the length of each control and variant run (step 4).
    public static let standardDuration: TimeInterval = 30 * 60
    /// Eight hours: the overnight low-demand lock run (step 5).
    public static let overnightDuration: TimeInterval = 8 * 60 * 60
    /// No single trial is planned longer than one night.
    public static let maximumDuration: TimeInterval = 12 * 60 * 60

    public let strategy: Strategy
    public let lifecycle: Lifecycle
    public let duration: TimeInterval

    public init(strategy: Strategy, lifecycle: Lifecycle,
                duration: TimeInterval = RecoveryExperiment.standardDuration) {
        self.strategy = strategy
        self.lifecycle = lifecycle
        self.duration = duration
    }

    public var isControl: Bool { strategy == .control }

    /// The variable this trial changes, or nil for the control or an invalid variant.
    public var changedVariable: Variable? {
        let changed = strategy.changedVariables
        return changed.count == 1 ? changed[0] : nil
    }

    /// The control this trial must be compared against: same lifecycle and duration.
    public var matchingControl: RecoveryExperiment {
        RecoveryExperiment(strategy: .control, lifecycle: lifecycle, duration: duration)
    }

    /// Stable name for exported traces and run notes, e.g. "W2-lockIdle-hb15-1800s".
    public var identifier: String {
        let seconds = duration.isFinite && abs(duration) < 1e12 ? "\(Int(duration.rounded()))s" : "invalid"
        return "W2-\(lifecycle.rawValue)-\(strategy.token)-\(seconds)"
    }

    public var validationErrors: [ValidationError] {
        var errors: [ValidationError] = []
        let changed = strategy.changedVariables
        if changed.count > 1 { errors.append(.changesMoreThanOneVariable(changed)) }
        if !(duration > 0) || !duration.isFinite {
            errors.append(.nonPositiveDuration)
        } else if duration > Self.maximumDuration {
            errors.append(.durationExceedsLimit)
        }
        return errors
    }

    public var isValid: Bool { validationErrors.isEmpty }

    public func validate() throws {
        if let first = validationErrors.first { throw first }
    }

    /// The 30-minute matrix in protocol order. First the control under every lifecycle
    /// (step 4), then each variant (step 5, `Strategy.variants` order) under every
    /// lifecycle, so each variant has a control with the same lifecycle and duration.
    public static func matrix(lifecycles: [Lifecycle] = Lifecycle.allCases,
                              duration: TimeInterval = RecoveryExperiment.standardDuration) -> [RecoveryExperiment] {
        var trials = lifecycles.map { RecoveryExperiment(strategy: .control, lifecycle: $0, duration: duration) }
        for strategy in Strategy.variants {
            trials += lifecycles.map { RecoveryExperiment(strategy: strategy, lifecycle: $0, duration: duration) }
        }
        return trials
    }

    /// Overnight repeats of the best valid strategies (step 5): for each, an 8-hour
    /// low-demand lock run and a separate burst run. The control is always included
    /// first so the overnight results have a baseline. Invalid strategies and duplicates
    /// are dropped.
    public static func overnight(best: [Strategy],
                                 duration: TimeInterval = RecoveryExperiment.overnightDuration,
                                 burstDuration: TimeInterval = RecoveryExperiment.overnightDuration) -> [RecoveryExperiment] {
        var strategies: [Strategy] = [.control]
        for strategy in best where strategy.changedVariables.count <= 1 && !strategies.contains(strategy) {
            strategies.append(strategy)
        }
        var trials: [RecoveryExperiment] = []
        for strategy in strategies {
            trials.append(RecoveryExperiment(strategy: strategy, lifecycle: .lockIdle, duration: duration))
            trials.append(RecoveryExperiment(strategy: strategy, lifecycle: .lockBursts, duration: burstDuration))
        }
        return trials
    }
}
