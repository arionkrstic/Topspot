import Foundation

/// W2.3 heartbeat switch (docs/RECOVERY.md): a fixed-cadence liveness check on BLE control.
///
/// The client sends a `ControlMessage.ping` every `interval` while the session is
/// authenticated, using the D18 ping/pong the gateway already answers. Pings are ordinary
/// sealed control messages, so they go out only through the authenticated session and only to
/// a gateway that advertised `ControlFeatures.controlPing`; an older gateway would not decode
/// one. Any control message received from the authenticated peer counts as an answer, not only
/// the matching pong, because the gateway rate-limits pongs (one a second) and the D18 latency
/// probe may have used that slot.
///
/// One ping serves both checks (P2.2): in an interval in which the peer answered a D18 latency
/// probe (`noteProbeAnswer`), that round trip already proved BLE control alive, so no heartbeat
/// ping is sent. The probe pings only while BLE carries flowing data in Auto, so while it runs
/// the heartbeat adds no pings of its own, and at all other times the heartbeat pings as before.
/// Misses are counted exactly as before, so the loss bound is unchanged.
///
/// Every interval that passes with no message from the peer is one miss. After `missBudget`
/// misses, the next due time declares BLE control lost, so loss is declared at most
/// `(missBudget + 1) * interval` after the last message from the peer, or after the heartbeat
/// started if none arrived since. Before the peer's capability advert arrives no ping is sent
/// (its features are unknown) but the intervals still count, so a link that authenticates and
/// then goes silent is also caught. A peer whose advert lacks `controlPing` gets no heartbeat.
///
/// Pure and clock-free: the caller supplies monotonic `now` and wakes at `nextDue`. Identifiers
/// use the upper half of the 32-bit space, so they never collide with
/// `ControlLatencyProbe`, which counts up from 1.
public struct ControlHeartbeat: Equatable, Sendable {
    /// What to do at a wake.
    public enum Decision: Equatable, Sendable {
        /// Nothing is due.
        case none
        /// Send this ping over BLE control and wake again at `wakeAt`.
        case send(ControlPing, wakeAt: TimeInterval)
        /// An interval passed with no ping allowed (the peer's advert has not arrived) or needed
        /// (the peer answered a latency probe during it): wake again at `wakeAt`.
        case wait(wakeAt: TimeInterval)
        /// `missBudget` intervals passed without a message from the peer: BLE control is lost.
        case controlLost
    }

    /// Consecutive silent intervals tolerated before control is declared lost.
    public static let defaultMissBudget = 3
    /// Heartbeat ping identifiers are `identifierBase | serial`.
    public static let identifierBase: UInt32 = 0x8000_0000

    public let interval: TimeInterval
    public let missBudget: Int
    public private(set) var isRunning = false
    /// Intervals that ended since the last message from the peer (or since `start`).
    public private(set) var misses = 0
    public private(set) var nextDue: TimeInterval?
    /// Pings handed out since this value was created, across starts.
    public private(set) var pingsSent = 0
    /// The peer answered a latency probe since the last due time, or since `start`.
    public private(set) var probeAnsweredThisInterval = false
    private var serial: UInt32 = 0

    /// - Parameter interval: seconds between heartbeats; values that are not finite or below
    ///   1 s become 5 s, values above an hour become an hour.
    public init(interval: TimeInterval, missBudget: Int = ControlHeartbeat.defaultMissBudget) {
        if !interval.isFinite || interval < 1 {
            self.interval = 5
        } else {
            self.interval = min(interval, 3600)
        }
        self.missBudget = max(1, missBudget)
    }

    /// Longest time control can stay up without a message from the peer.
    public var lossBound: TimeInterval { Double(missBudget + 1) * interval }

    /// Starts (or restarts) the heartbeat when the peer authenticates. Returns the first wake time.
    public mutating func start(now: TimeInterval) -> TimeInterval {
        isRunning = true
        misses = 0
        probeAnsweredThisInterval = false
        let due = now + interval
        nextDue = due
        return due
    }

    /// Stops the heartbeat, for example when control is lost or the session ends.
    public mutating func stop() {
        isRunning = false
        misses = 0
        probeAnsweredThisInterval = false
        nextDue = nil
    }

    /// A control message arrived from the authenticated peer.
    public mutating func noteInbound(now: TimeInterval) {
        guard isRunning else { return }
        misses = 0
    }

    /// The peer answered a D18 latency probe (a pong outside the heartbeat's identifier range):
    /// it counts as a message from the peer, and this interval needs no heartbeat ping.
    public mutating func noteProbeAnswer(now: TimeInterval) {
        guard isRunning else { return }
        noteInbound(now: now)
        probeAnsweredThisInterval = true
    }

    /// Called at every wake while the session is authenticated.
    /// - Parameter mayPing: the peer's advert on this link arrived and includes `controlPing`.
    public mutating func poll(now: TimeInterval, mayPing: Bool) -> Decision {
        guard isRunning, let due = nextDue, now.isFinite, now >= due else { return .none }
        if misses >= missBudget {
            stop()
            return .controlLost
        }
        misses += 1
        let wake = now + interval
        nextDue = wake
        let shared = probeAnsweredThisInterval
        probeAnsweredThisInterval = false
        guard mayPing, !shared else { return .wait(wakeAt: wake) }
        let ping = ControlPing(id: Self.identifierBase | (serial & 0x7FFF_FFFF))
        serial &+= 1
        pingsSent += 1
        return .send(ping, wakeAt: wake)
    }
}
