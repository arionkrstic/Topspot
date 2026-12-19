import Foundation

/// One reading of the gateway's data-plane counters for the current client.
public struct GatewayDemandReading: Equatable, Sendable {
    /// Monotonic seconds on the gateway's clock.
    public var time: TimeInterval
    /// Cumulative bytes received from the Internet for this client. A value below the previous
    /// reading's is a restart and starts a new series.
    public var bytesFromInternet: UInt64
    /// Bytes queued toward the client on the active data link, now: the BLE outbox's data bytes
    /// or what waits to be written to the peer Wi-Fi or USB stream.
    public var queuedBytes: Int
    /// Age of the oldest queued byte, now; ignored when the queue is empty.
    public var oldestQueuedAge: TimeInterval

    public init(time: TimeInterval, bytesFromInternet: UInt64, queuedBytes: Int = 0, oldestQueuedAge: TimeInterval = 0) {
        self.time = time
        self.bytesFromInternet = bytesFromInternet
        self.queuedBytes = queuedBytes
        self.oldestQueuedAge = oldestQueuedAge
    }
}

public struct GatewayDemandConfiguration: Equatable, Sendable {
    /// Reports are at least this far apart...
    public var minimumInterval: TimeInterval = 1
    /// ...less this much timer slack, so a one-second timer that fires a little early does not
    /// skip a report.
    public var timerSlack: TimeInterval = 0.05
    /// While the queue is non-empty, an unchanged report is still repeated this often.
    public var heartbeatInterval: TimeInterval = 5
    /// Readings further apart than this (a suspended app, a stalled timer) cannot say when
    /// bytes arrived, so the next report carries no span and the client derives no rate.
    public var maximumGap: TimeInterval = 5

    public init(minimumInterval: TimeInterval = 1, timerSlack: TimeInterval = 0.05,
                heartbeatInterval: TimeInterval = 5, maximumGap: TimeInterval = 5) {
        self.minimumInterval = minimumInterval
        self.timerSlack = timerSlack
        self.heartbeatInterval = heartbeatInterval
        self.maximumGap = maximumGap
    }
}

/// Turns the gateway's counters into `GatewayDemandReport`s for the client (D16).
///
/// Pure: no clock, timer or I/O. The iPhone app passes a reading about once a second; the
/// helper returns a report when one should be sent:
/// - at most once per `minimumInterval` (less `timerSlack`);
/// - the first reading of a series always produces a report, so the client has a baseline;
/// - after that, only when the counter, the queue or its age changed, once more when the
///   download stops (so the client sees the rate fall to zero at once), or every
///   `heartbeatInterval` while the queue is non-empty (a running download changes the
///   counter, so it is reported every interval anyway);
/// - nothing at all while the gateway is idle.
///
/// Each report carries the span of gateway time over which its counter grew since the
/// previous report. Readings where the counter had not moved since the last report move the
/// start of that span forward, so bytes that arrived after a quiet period are not averaged
/// over the quiet period. `GatewayMachine` owns one and sends its reports only to the
/// authenticated current client that advertised `ControlFeatures.gatewayDemand`.
public struct GatewayDemand: Sendable {
    public let configuration: GatewayDemandConfiguration
    /// Reports produced since this helper was made (not reset by `reset()`).
    public private(set) var reportsProduced = 0

    private var lastReport: GatewayDemandReport?
    private var lastSentAt: TimeInterval?
    private var lastReadingAt: TimeInterval?
    /// The latest reading time at which the counter still equalled the last reported value:
    /// every byte reported next arrived after it. Nil when unknown.
    private var spanStart: TimeInterval?
    private var downloadRunning = false

    public init(configuration: GatewayDemandConfiguration = GatewayDemandConfiguration()) {
        var configuration = configuration
        if !(configuration.minimumInterval > 0) || !configuration.minimumInterval.isFinite { configuration.minimumInterval = 1 }
        if !(configuration.timerSlack >= 0) || configuration.timerSlack >= configuration.minimumInterval {
            configuration.timerSlack = 0
        }
        if !(configuration.heartbeatInterval >= configuration.minimumInterval) {
            configuration.heartbeatInterval = configuration.minimumInterval
        }
        if !(configuration.maximumGap >= configuration.minimumInterval) { configuration.maximumGap = configuration.minimumInterval }
        self.configuration = configuration
    }

    /// Starts a new series: the next reading produces a baseline report. Call when the client
    /// changes or control is lost; `GatewayMachine` does this itself.
    public mutating func reset() {
        lastReport = nil
        lastSentAt = nil
        lastReadingAt = nil
        spanStart = nil
        downloadRunning = false
    }

    /// Takes one reading. Returns the report to send, if one is due.
    public mutating func next(_ reading: GatewayDemandReading) -> GatewayDemandReport? {
        let now = reading.time
        guard now.isFinite else { return nil }
        if let previous = lastReadingAt {
            if now < previous {
                // The clock went backwards: nothing measured against it holds.
                spanStart = nil
                lastSentAt = nil
            } else if now - previous > configuration.maximumGap {
                spanStart = nil
            }
        }
        lastReadingAt = now

        let counter = min(reading.bytesFromInternet, GatewayDemandReport.maximumCounter)
        if let last = lastReport, counter < last.bytesFromInternet {
            // The counter restarted: a new series, with no span to the old one.
            lastReport = nil
            spanStart = nil
            downloadRunning = false
        }
        let queued = UInt32(clamping: max(0, reading.queuedBytes))
        let age = reading.oldestQueuedAge.isFinite ? max(0, reading.oldestQueuedAge) : 0
        let ageMilliseconds = queued == 0 ? 0 : UInt32(min((age * 1000).rounded(), Double(GatewayDemandReport.maximumAgeMilliseconds)))
        let candidate = GatewayDemandReport(queuedBytes: queued, oldestQueuedAgeMilliseconds: ageMilliseconds,
                                            bytesFromInternet: counter, spanMilliseconds: 0)

        guard shouldSend(candidate, now: now) else {
            if let last = lastReport, counter == last.bytesFromInternet { spanStart = now }
            return nil
        }

        var span: UInt32 = 0
        if lastReport != nil, let start = spanStart {
            let milliseconds = ((now - start) * 1000).rounded()
            if milliseconds > 0, milliseconds <= Double(GatewayDemandReport.maximumSpanMilliseconds) {
                span = UInt32(milliseconds)
            }
        }
        let report = GatewayDemandReport(queuedBytes: candidate.queuedBytes,
                                         oldestQueuedAgeMilliseconds: candidate.oldestQueuedAgeMilliseconds,
                                         bytesFromInternet: counter, spanMilliseconds: span)
        downloadRunning = lastReport.map { counter > $0.bytesFromInternet } ?? false
        lastReport = report
        lastSentAt = now
        spanStart = now
        reportsProduced += 1
        return report
    }

    private func shouldSend(_ candidate: GatewayDemandReport, now: TimeInterval) -> Bool {
        if let sentAt = lastSentAt, now - sentAt < configuration.minimumInterval - configuration.timerSlack {
            return false
        }
        guard let last = lastReport, let sentAt = lastSentAt else { return true }
        if candidate.bytesFromInternet != last.bytesFromInternet { return true }
        if candidate.queuedBytes != last.queuedBytes { return true }
        if candidate.oldestQueuedAgeMilliseconds != last.oldestQueuedAgeMilliseconds { return true }
        // The counter stopped: say so once, so the client's rate falls to zero now.
        if downloadRunning { return true }
        let live = candidate.queuedBytes > 0
        return live && now - sentAt >= configuration.heartbeatInterval - configuration.timerSlack
    }
}
