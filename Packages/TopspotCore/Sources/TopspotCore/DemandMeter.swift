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

    public init(sample: DemandSample, uplinkBytesPerSecond: Double, downlinkBytesPerSecond: Double,
                bytes: UInt64, window: TimeInterval, oldestQueuedAge: TimeInterval, counterReset: Bool) {
        self.sample = sample
        self.uplinkBytesPerSecond = uplinkBytesPerSecond
        self.downlinkBytesPerSecond = downlinkBytesPerSecond
        self.bytes = bytes
        self.window = window
        self.oldestQueuedAge = oldestQueuedAge
        self.counterReset = counterReset
    }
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

    public init(interval: TimeInterval = 1, maximumGap: TimeInterval = 5, queueAgeCountsAsDelay: Bool = true) {
        self.interval = interval
        self.maximumGap = maximumGap
        self.queueAgeCountsAsDelay = queueAgeCountsAsDelay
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
public struct DemandMeter: Sendable {
    public let configuration: DemandMeterConfiguration
    /// Counter restarts seen (each counter separately); each restarted counter counts from zero.
    public private(set) var counterResets = 0
    /// Readings that started a new baseline after a gap or a clock that went backwards.
    public private(set) var gaps = 0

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
        self.configuration = configuration
    }

    private var tolerance: TimeInterval { configuration.interval / 4 }

    /// Forgets the baseline; the next reading starts a new one. Counts are kept.
    public mutating func reset() {
        previous = nil
        clearWindow()
    }

    /// A measured round trip of an interactive exchange. The window keeps its largest.
    public mutating func noteInteractiveLatency(_ latency: TimeInterval) {
        guard latency.isFinite, latency >= 0 else { return }
        windowLatency = max(windowLatency ?? 0, latency)
    }

    /// Takes one reading. Returns a measurement when a grid point is due.
    public mutating func record(_ reading: DemandReading) -> DemandMeasurement? {
        guard reading.time.isFinite else { return nil }
        guard let last = previous else {
            start(at: reading)
            return nil
        }
        let step = reading.time - last.time
        if step < 0 || step > configuration.maximumGap {
            gaps += 1
            start(at: reading)
            return nil
        }
        let upDelta = delta(from: last.bytesFromApps, to: reading.bytesFromApps)
        let downDelta = delta(from: last.bytesForApps, to: reading.bytesForApps)
        windowUp &+= upDelta
        windowDown &+= downDelta
        previous = reading

        guard reading.time > nextSampleAt - tolerance else { return nil }
        let window = reading.time - windowStart
        guard window > 0 else { return nil }
        let up = Double(windowUp) / window
        let down = Double(windowDown) / window
        let queued = max(0, reading.queuedBytes)
        let age = queued > 0 ? max(0, reading.oldestQueuedAge.isFinite ? reading.oldestQueuedAge : 0) : 0
        var latency = windowLatency
        if configuration.queueAgeCountsAsDelay, age > 0 { latency = max(latency ?? 0, age) }
        let measurement = DemandMeasurement(
            sample: DemandSample(time: reading.time, offeredBytesPerSecond: up + down,
                                 queuedBytes: queued, interactiveLatency: latency),
            uplinkBytesPerSecond: up, downlinkBytesPerSecond: down,
            bytes: windowUp &+ windowDown, window: window, oldestQueuedAge: age, counterReset: windowReset)

        windowStart = reading.time
        // The first later grid point this reading is not already due for.
        let behind = reading.time + tolerance - nextSampleAt
        nextSampleAt += max(1, (behind / configuration.interval).rounded(.up)) * configuration.interval
        windowUp = 0
        windowDown = 0
        windowReset = false
        windowLatency = nil
        return measurement
    }

    // MARK: - Private

    private mutating func start(at reading: DemandReading) {
        previous = reading
        clearWindow()
        windowStart = reading.time
        nextSampleAt = reading.time + configuration.interval
    }

    private mutating func clearWindow() {
        windowUp = 0
        windowDown = 0
        windowReset = false
        windowLatency = nil
    }

    /// A counter below its last value restarted from zero since then: everything it shows now
    /// was offered after the restart. Bytes counted between the last reading and the restart
    /// are lost, which can only under-state demand by one reading's worth.
    private mutating func delta(from old: UInt64, to new: UInt64) -> UInt64 {
        if new >= old { return new - old }
        counterResets += 1
        windowReset = true
        return new
    }
}
