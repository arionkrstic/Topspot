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
/// One ping per round trip (P2.2, widened for idle links): in an interval in which a pong arrived, a
/// round trip over BLE control already proved it alive in both directions, so the next due time
/// sends no heartbeat ping. Any pong counts: the answer to a D18 latency probe
/// (`ControlLatencyProbe`), which pings only while BLE carries flowing data in Auto, and the
/// answer to the heartbeat's own ping. On an idle link the heartbeat therefore pings every other
/// interval (ping, answer, one quiet interval, ping), half the pings and pongs of before. Other
/// messages reset the misses but do not replace the ping: they prove only the gateway-to-Mac
/// direction. Misses are counted exactly as before, so the loss bound is unchanged.
///
/// One wake per ping (idle pass): a due time that follows an answered interval can neither ping nor
/// declare loss (the misses were reset by the answer), so `nextDue` skips it and names the due
/// time after it. `poll` then applies the skipped due time first, as it would have run then:
/// one miss, reset again by any message received after it. The loss decision and the misses
/// counted at every due time are the ones a wake at each interval would give; `misses` is only
/// brought up to date at the next poll.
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
        /// (a pong arrived during it): wake again at `wakeAt`.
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
    /// Intervals that ended since the last message from the peer (or since `start`), as of the
    /// last `poll`: a due time skipped after an answered interval is counted at the next one.
    public private(set) var misses = 0
    /// Pings handed out since this value was created, across starts.
    public private(set) var pingsSent = 0
    /// A pong (an answer to the heartbeat's own ping or to a latency probe) arrived since the
    /// last due time that was applied, or since `start`. Implies `misses == 0`.
    public private(set) var answeredThisInterval = false
    /// The end of the current interval: the due time a wake at every interval would use.
    private var intervalEnd: TimeInterval?
    /// When the last message and the last pong from the peer arrived, to place them on either
    /// side of a skipped due time.
    private var lastInboundAt: TimeInterval?
    private var lastAnswerAt: TimeInterval?
    private var serial: UInt32 = 0

    /// When `poll` next has something to do: the end of the current interval, or, after a pong
    /// in it, the end of the next one (that due time could only count a miss). Nil when stopped.
    public var nextDue: TimeInterval? {
        guard isRunning, let end = intervalEnd else { return nil }
        return answeredThisInterval ? end + interval : end
    }

    /// - Parameter interval: seconds between heartbeats; values that are not finite or below
    ///   1 s become 5 s, values above an hour become an hour.
    public init(interval: TimeInterval, missBudget: Int = ControlHeartbeat.defaultMissBudget) {
        self.interval = !interval.isFinite || interval < 1 ? 5 : min(interval, 3600)
        self.missBudget = max(1, missBudget)
    }

    /// Longest time control can stay up without a message from the peer.
    public var lossBound: TimeInterval { Double(missBudget + 1) * interval }

    /// Starts (or restarts) the heartbeat when the peer authenticates. Returns the first wake time.
    public mutating func start(now: TimeInterval) -> TimeInterval {
        (isRunning, misses, answeredThisInterval, intervalEnd) = (true, 0, false, now + interval)
        (lastInboundAt, lastAnswerAt) = (nil, nil)
        return now + interval
    }

    /// Stops the heartbeat, for example when control is lost or the session ends.
    public mutating func stop() {
        (isRunning, misses, answeredThisInterval, intervalEnd) = (false, 0, false, nil)
        (lastInboundAt, lastAnswerAt) = (nil, nil)
    }

    /// A control message arrived from the authenticated peer.
    public mutating func noteInbound(now: TimeInterval) {
        guard isRunning else { return }
        misses = 0
        lastInboundAt = now
    }

    /// A pong arrived from the authenticated peer, answering the heartbeat's own ping or a D18
    /// latency probe: it counts as a message from the peer, and a round trip proved control
    /// alive in this interval, so the due time that ends it sends no ping.
    public mutating func notePong(now: TimeInterval) {
        guard isRunning else { return }
        noteInbound(now: now)
        lastAnswerAt = now
        answeredThisInterval = true
    }

    /// Called at every wake while the session is authenticated.
    /// - Parameter mayPing: the peer's advert on this link arrived and includes `controlPing`.
    public mutating func poll(now: TimeInterval, mayPing: Bool) -> Decision {
        guard isRunning, let due = nextDue, let end = intervalEnd, now.isFinite, now >= due else { return .none }
        if answeredThisInterval {
            // The due time at `end` was skipped: a pong had reset the misses, so it could only
            // count one miss and send no ping. Apply it as it would have run then; a message or a
            // pong after it belongs to the interval that follows.
            misses = (lastInboundAt ?? -.infinity) > end ? 0 : 1
            answeredThisInterval = (lastAnswerAt ?? -.infinity) > end
        }
        if misses >= missBudget {
            stop()
            return .controlLost
        }
        misses += 1
        let wake = now + interval
        intervalEnd = wake
        let shared = answeredThisInterval
        answeredThisInterval = false
        guard mayPing, !shared else { return .wait(wakeAt: wake) }
        let ping = ControlPing(id: Self.identifierBase | (serial & 0x7FFF_FFFF))
        serial &+= 1
        pingsSent += 1
        return .send(ping, wakeAt: wake)
    }
}
