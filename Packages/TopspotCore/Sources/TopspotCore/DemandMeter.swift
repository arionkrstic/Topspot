import Foundation

/// One reading of the data plane's counters, taken whenever the adapter likes.
///
/// The byte counters are cumulative and count what applications *offered*: bytes Topspot
/// accepted from an application to send, and bytes arriving for applications. Neither is the
/// link's delivered throughput; a saturated BLE link must still show the demand behind it
/// (docs/DESIGN.md D03). Counters may restart from zero, for example when the local proxy is
/// recreated; the meter detects that.
public struct DemandReading: Equatable, Sendable {
    public var time: TimeInterval
    /// Cumulative bytes accepted from applications for sending (uplink).
    public var bytesFromApps: UInt64
    /// Cumulative bytes arriving for applications (downlink). On the client this is bounded by
    /// what the current link delivers; the gateway sees the true downlink backlog.
    public var bytesForApps: UInt64
    /// Bytes accepted but not yet written to the link, now.
    public var queuedBytes: Int
    /// Age of the oldest byte still queued, now; 0 when the queue is empty.
    public var oldestQueuedAge: TimeInterval

    public init(time: TimeInterval, bytesFromApps: UInt64, bytesForApps: UInt64,
                queuedBytes: Int = 0, oldestQueuedAge: TimeInterval = 0) {
        self.time = time
        self.bytesFromApps = bytesFromApps
        self.bytesForApps = bytesForApps
        self.queuedBytes = queuedBytes
        self.oldestQueuedAge = oldestQueuedAge
    }
}

/// One emitted sample, with the figures behind it for display and traces.
public struct DemandMeasurement: Equatable, Sendable {
    /// What the policy reads.
    public var sample: DemandSample
    public var uplinkBytesPerSecond: Double
    public var downlinkBytesPerSecond: Double
    /// Bytes offered in this window, both directions.
    public var bytes: UInt64
    /// The window this sample covers: from the previous sample (or baseline) to now.
    public var window: TimeInterval
    public var oldestQueuedAge: TimeInterval
    /// True when a counter restarted inside this window.
    public var counterReset: Bool
    /// True when a fresh gateway report contributed: its queue and age always, and its
    /// Internet-side download rate when it had one.
    public var includesGatewayReport: Bool
    /// The gateway's queue toward this client included in `sample.queuedBytes`.
    public var gatewayQueuedBytes: Int
}

public struct DemandMeterConfiguration: Equatable, Sendable {
    /// Samples fall on a fixed grid of this spacing from the first reading.
    public var interval: TimeInterval = 1
    /// A reading this long after the previous one starts a new baseline instead of a sample:
    /// bytes offered across a suspension or a stalled timer cannot be placed in time.
    public var maximumGap: TimeInterval = 5
    /// Data that has waited this long in the queue has been delayed at least this long, so the
    /// oldest queue age counts as observed interactive delay (D03 "unacceptable interactive
    /// delay"). A hypothesis to calibrate, like the policy's thresholds.
    public var queueAgeCountsAsDelay = true
    /// A gateway report received longer ago than this, on the reading's clock, is stale and
    /// ignored: the sample falls back to the Mac's own counters and queue.
    public var gatewayReportMaximumAge: TimeInterval = 3
    /// P2.2: once the link has been quiet for `quietSamplesBeforeIdle` samples in a row, readings
    /// may be this far apart. Kept at most `maximumGap - interval`, so a reading on the slower
    /// timer still yields a sample instead of a new baseline.
    public var idleInterval: TimeInterval = 4
    /// Consecutive quiet samples (below `quietRate`, nothing queued, no delay seen) before
    /// readings may slow to `idleInterval`. Any other sample returns to `interval` at once.
    public var quietSamplesBeforeIdle = 3
    /// Offered bytes per second below which a sample counts as quiet: far under the D03
    /// promotion rate, so background chatter does not keep the timer fast.
    public var quietRate: Double = 1_000
    /// R4, D28: how far apart readings may be while a session has nothing to sample (the Mac's
    /// session gave up and waits for Connect). The iPhone's interval with no client. Longer than
    /// `maximumGap` on purpose: each such reading starts a new baseline instead of a sample, so
    /// no rate is ever divided across the gap.
    public static let unattendedInterval: TimeInterval = 30

    public init(interval: TimeInterval = 1, maximumGap: TimeInterval = 5, queueAgeCountsAsDelay: Bool = true,
                gatewayReportMaximumAge: TimeInterval = 3, idleInterval: TimeInterval = 4,
                quietSamplesBeforeIdle: Int = 3, quietRate: Double = 1_000) {
        self.interval = interval
        self.maximumGap = maximumGap
        self.queueAgeCountsAsDelay = queueAgeCountsAsDelay
        self.gatewayReportMaximumAge = gatewayReportMaximumAge
        self.idleInterval = idleInterval
        self.quietSamplesBeforeIdle = quietSamplesBeforeIdle
        self.quietRate = quietRate
    }
}

/// Turns cumulative data-plane counters into `DemandSample`s at a fixed interval.
///
/// Pure: no clock, timer or I/O. The adapter passes a reading with a monotonic time as often
/// as it likes (once per interval is enough); the meter returns a measurement when a grid
/// point is due. Every reading contributes its byte deltas, so a counter that restarts
/// between two samples is still counted from its restart. A reading less than a quarter of
/// an interval early already takes its grid point, so a jittery one-second timer does not skip
/// samples; a late reading takes the grid point it passed and the next one stays on the grid.
/// Rates are always divided by the real window, never the nominal interval.
///
/// Offered rate is (uplink + downlink bytes offered in the window) / window length.
/// `queuedBytes` is the latest reading's, not an average: a backlog is acted on as it stands.
///
/// Gateway reports (`noteGatewayReport`) close the Mac's blind spots: the Mac's download
/// counter cannot exceed what the current link delivers, and the Mac cannot see what waits on
/// the iPhone. While the latest report is fresh (received at most
/// `gatewayReportMaximumAge` before the reading), the downlink rate is the gateway's
/// Internet-side rate when the report has one (counter difference to the previous report over
/// the report's own gateway-clock span, so the two clocks are never compared), and the
/// gateway's queue and its age are added to the Mac's. A stale report counts for nothing.
///
/// Interactive latency comes from `noteInteractiveLatency`, which `TransportCoordinator` feeds
/// with BLE control round trips while BLE carries data, and from the oldest queue age.
///
/// `recommendedInterval` (P2.2) tells the adapter how long it may wait before the next reading:
/// `interval` until a baseline exists and while samples show demand, `idleInterval` after
/// `quietSamplesBeforeIdle` quiet samples in a row. A burst that starts just after an idle
/// reading is seen at the next one, at most `idleInterval` later, and the meter returns to
/// `interval` from that sample on.
public struct DemandMeter: Sendable {
    public let configuration: DemandMeterConfiguration
    /// Last completed rate window on the current baseline. Early readings retain it;
    /// a gap, backward clock, or explicit reset means no rate has been measured yet.
    public private(set) var latestMeasurement: DemandMeasurement?
    /// Counter restarts seen (each counter separately); each restarted counter counts from zero.
    public private(set) var counterResets = 0
    /// Readings that started a new baseline after a gap or a clock that went backwards.
    public private(set) var gaps = 0
    /// Gateway reports taken in.
    public private(set) var gatewayReports = 0
    /// Quiet samples in a row, counted up to `quietSamplesBeforeIdle` (P2.2).
    public private(set) var quietSamples = 0

    /// The latest gateway report and when it was received, on the reading clock.
    private var gateway: (report: GatewayDemandReport, at: TimeInterval)?
    /// Internet-side bytes per second from the latest report and the one before it.
    private var gatewayDownlinkRate: Double?

    private var previous: DemandReading?
    private var windowStart: TimeInterval = 0
    private var nextSampleAt: TimeInterval = 0
    private var windowUp: UInt64 = 0
    private var windowDown: UInt64 = 0
    private var windowReset = false
    private var windowLatency: TimeInterval?

    public init(configuration: DemandMeterConfiguration = DemandMeterConfiguration()) {
        var configuration = configuration
        if !(configuration.interval > 0) || !configuration.interval.isFinite { configuration.interval = 1 }
        if !(configuration.maximumGap >= configuration.interval) { configuration.maximumGap = configuration.interval }
        if !(configuration.gatewayReportMaximumAge >= 0) || !configuration.gatewayReportMaximumAge.isFinite {
            configuration.gatewayReportMaximumAge = 3
        }
        let idleLimit = max(configuration.interval, configuration.maximumGap - configuration.interval)
        configuration.idleInterval = configuration.idleInterval.isNaN ? configuration.interval
            : Deadline.clamped(configuration.idleInterval, to: configuration.interval...idleLimit)
        configuration.quietSamplesBeforeIdle = max(1, configuration.quietSamplesBeforeIdle)
        if !(configuration.quietRate >= 0) { configuration.quietRate = 0 }
        self.configuration = configuration
    }

    private var tolerance: TimeInterval { configuration.interval / 4 }

    /// How long the adapter may wait before its next reading (P2.2): `idleInterval` after
    /// `quietSamplesBeforeIdle` quiet samples in a row, otherwise `interval`.
    public var recommendedInterval: TimeInterval {
        quietSamples >= configuration.quietSamplesBeforeIdle ? configuration.idleInterval : configuration.interval
    }

    /// Forgets the baseline and any gateway report; the next reading starts a new one.
    /// Counts are kept.
    public mutating func reset() {
        previous = nil
        latestMeasurement = nil
        quietSamples = 0
        clearWindow()
        forgetGatewayReports()
    }

    /// Takes in one gateway report, stamped with the time it was received on the reading
    /// clock. Its rate, if any, is relative to the previous report taken in since the last
    /// `forgetGatewayReports()`; call that whenever the control session ends, so a report
    /// from a new session is never compared with an old one.
    public mutating func noteGatewayReport(_ report: GatewayDemandReport, receivedAt time: TimeInterval) {
        guard time.isFinite else { return }
        if let previous = gateway?.report, report.spanMilliseconds > 0,
           report.bytesFromInternet >= previous.bytesFromInternet {
            gatewayDownlinkRate = Double(report.bytesFromInternet - previous.bytesFromInternet) / report.span
        } else {
            gatewayDownlinkRate = nil
        }
        gateway = (report, time)
        gatewayReports += 1
    }

    /// Drops gateway reports; samples use the Mac's counters until the next one arrives.
    public mutating func forgetGatewayReports() {
        gateway = nil
        gatewayDownlinkRate = nil
    }

    /// The authenticated control generation ended. Drop its pending delay and remote
    /// observations, but retain local application counters and the sampling window.
    mutating func forgetControlMeasurements() {
        forgetInteractiveLatency()
        forgetGatewayReports()
    }

    /// Keep counters and remote demand, but do not attribute an old BLE path's
    /// measured delay to the next data path in the same sampling window.
    mutating func forgetInteractiveLatency() { windowLatency = nil }

    /// A measured round trip of an interactive exchange. The window keeps its largest.
    public mutating func noteInteractiveLatency(_ latency: TimeInterval) {
        guard latency.isFinite, latency >= 0 else { return }
        windowLatency = max(windowLatency ?? 0, latency)
    }

    /// Takes one reading. Returns a measurement when a grid point is due.
    public mutating func record(_ reading: DemandReading) -> DemandMeasurement? {
        guard reading.time.isFinite else { return nil }
        guard let last = previous else { start(at: reading); return nil }
        let step = reading.time - last.time
        guard step >= 0, step <= configuration.maximumGap else { gaps += 1; start(at: reading); return nil }
        let upDelta = delta(from: last.bytesFromApps, to: reading.bytesFromApps)
        let downDelta = delta(from: last.bytesForApps, to: reading.bytesForApps)
        windowUp &+= upDelta
        windowDown &+= downDelta
        previous = reading

        guard reading.time > nextSampleAt - tolerance else { return nil }
        let window = reading.time - windowStart
        guard window > 0 else { return nil }
        let up = Double(windowUp) / window
        var down = Double(windowDown) / window
        var queued = max(0, reading.queuedBytes)
        var age = queued > 0 ? max(0, reading.oldestQueuedAge.isFinite ? reading.oldestQueuedAge : 0) : 0
        var gatewayQueued = 0
        var includesGateway = false
        if let gateway, abs(reading.time - gateway.at) <= configuration.gatewayReportMaximumAge {
            includesGateway = true
            if let rate = gatewayDownlinkRate { down = rate }
            gatewayQueued = Int(gateway.report.queuedBytes)
            if gatewayQueued > 0 {
                queued = queued > Int.max - gatewayQueued ? Int.max : queued + gatewayQueued
                age = max(age, gateway.report.oldestQueuedAge)
            }
        }
        var latency = windowLatency
        if configuration.queueAgeCountsAsDelay, age > 0 { latency = max(latency ?? 0, age) }
        let measurement = DemandMeasurement(
            sample: DemandSample(time: reading.time, offeredBytesPerSecond: up + down,
                                 queuedBytes: queued, interactiveLatency: latency),
            uplinkBytesPerSecond: up, downlinkBytesPerSecond: down,
            bytes: windowUp &+ windowDown, window: window, oldestQueuedAge: age, counterReset: windowReset,
            includesGatewayReport: includesGateway, gatewayQueuedBytes: gatewayQueued)

        let quiet = up + down < configuration.quietRate && queued == 0 && latency == nil
        quietSamples = quiet ? min(quietSamples + 1, configuration.quietSamplesBeforeIdle) : 0
        windowStart = reading.time
        // The first later grid point this reading is not already due for.
        let behind = reading.time + tolerance - nextSampleAt
        nextSampleAt += max(1, (behind / configuration.interval).rounded(.up)) * configuration.interval
        clearWindow()
        latestMeasurement = measurement
        return measurement
    }

    // MARK: - Private

    private mutating func start(at reading: DemandReading) {
        previous = reading
        latestMeasurement = nil
        quietSamples = 0
        clearWindow()
        windowStart = reading.time
        nextSampleAt = reading.time + configuration.interval
    }

    private mutating func clearWindow() {
        (windowUp, windowDown, windowReset, windowLatency) = (0, 0, false, nil)
    }

    /// `counterIncrease`, counting each restart: bytes counted between the last reading and a
    /// restart are lost, which can only under-state demand by one reading's worth.
    private mutating func delta(from old: UInt64, to new: UInt64) -> UInt64 {
        let step = counterIncrease(from: old, to: new)
        if step.restarted {
            counterResets += 1
            windowReset = true
        }
        return step.increase
    }
}

/// Paces BLE control round-trip probes and turns answers into round-trip times. Pure: the
/// caller supplies times from one monotonic clock and sends the pings it returns.
///
/// One ping is outstanding at a time. A pong counts only if it answers that ping; a late,
/// repeated or forged identifier is ignored. `TransportCoordinator` asks for a ping only in
/// Auto, while BLE carries data, data is flowing and the gateway advertised
/// `ControlFeatures.controlPing`; it resets the probe whenever control is lost.
///
/// What this measures: BLE control round-trip time, with control prioritized over data on
/// the link. While BLE carries data that is a proxy for interactive latency on the BLE path:
/// it includes the radio's connection interval and retransmissions but not time spent behind
/// queued data, which the queue age covers. It says nothing about peer Wi-Fi or USB latency,
/// so it is never used while another transport carries data.
public struct ControlLatencyProbe: Sendable {
    /// Pings are at least this far apart (less a twentieth, for timer jitter).
    public static let interval: TimeInterval = 5
    /// A ping unanswered this long is given up. The wait so far is reported as a round trip of
    /// at least this long, because control that slow is itself unacceptable interactive delay.
    public static let timeout: TimeInterval = 5
    public private(set) var pingsSent = 0
    public private(set) var answered = 0
    public private(set) var timedOut = 0
    private var nextID: UInt32 = 1
    private var outstanding: ControlPing?
    private var outstandingSince: TimeInterval = 0
    private var lastSentAt: TimeInterval?

    public init() {}

    /// True while a ping waits for its answer.
    public var awaitingAnswer: Bool { outstanding != nil }

    /// Forgets the outstanding ping and the pacing, for example when control is lost.
    /// Identifiers keep counting, so an answer from an earlier link never matches.
    public mutating func reset() {
        outstanding = nil
        lastSentAt = nil
    }

    /// Gives up a ping unanswered for `timeout`; returns how long it has waited.
    public mutating func expire(now: TimeInterval) -> TimeInterval? {
        guard outstanding != nil, now.isFinite, now - outstandingSince >= Self.timeout else { return nil }
        outstanding = nil
        timedOut += 1
        return now - outstandingSince
    }

    /// A ping to send now, if `eligible` and one is due.
    public mutating func pingIfDue(now: TimeInterval, eligible: Bool) -> ControlPing? {
        guard eligible, now.isFinite, outstanding == nil else { return nil }
        if let last = lastSentAt, now >= last, now - last < Self.interval - Self.interval / 20 { return nil }
        let ping = ControlPing(id: nextID)
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        outstanding = ping
        outstandingSince = now
        lastSentAt = now
        pingsSent += 1
        return ping
    }

    /// The round-trip time when `pong` answers the outstanding ping.
    public mutating func pongReceived(_ pong: ControlPing, now: TimeInterval) -> TimeInterval? {
        guard let waiting = outstanding, waiting == pong, now.isFinite, now >= outstandingSince else { return nil }
        outstanding = nil
        answered += 1
        return now - outstandingSince
    }
}
