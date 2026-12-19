import Foundation

/// T1.2 / W2.1: offline analysis of exported traces (`TraceRecorder.exportJSONLines`) from
/// both ends of one trial. Reads only the typed, redacted entries the recorder writes;
/// it never needs addresses, device identifiers or payload bytes.
///
/// Timeline: the client (Mac) trace is the reference. Gateway (iPhone) times are moved
/// onto it by adding a supplied clock offset, because each trace counts seconds from its
/// own start on its own monotonic clock. Outages are judged from client `status`
/// entries only, since only the client records `SessionStatus`.
///
/// "Online" follows `SessionStatus.hasInternet`: `online(...)`, or `controlRecovering`
/// while data still flows. An outage starts at the first non-online status after an
/// online one and ends at the next online status (recovered), at `stopped` (ended by
/// the user, not a reconnect) or at the end of observation (censored). A user stop
/// while online is not an outage.
///
/// Percentiles use the nearest-rank method on the sorted sample: the p-th percentile is
/// the value at 1-based rank ceil(p/100 · n). The median is the middle value, or the
/// mean of the two middle values for even n. Below `minimumSamplesForP95` samples no p95
/// is reported; read the minimum and maximum instead, as the trial protocol asks for raw
/// ranges on small samples.
///
/// Nothing here crashes on bad input: malformed lines are counted and skipped.
public enum TraceAnalysis {
    // MARK: - Types

    public enum Side: String, Equatable, Sendable {
        case client
        case gateway
    }

    /// One trace, parsed. Entries are sorted by time; lines with equal times keep file order.
    public struct ParsedTrace: Equatable, Sendable {
        public let entries: [TraceEntry]
        /// Non-empty lines that were not a valid entry, or whose time was negative or not finite.
        public let malformedLines: Int
        /// Valid lines whose time was earlier than a line before them in the file.
        public let outOfOrderLines: Int

        public init(entries: [TraceEntry], malformedLines: Int = 0, outOfOrderLines: Int = 0) {
            self.entries = entries
            self.malformedLines = malformedLines
            self.outOfOrderLines = outOfOrderLines
        }
    }

    /// An entry placed on the client's timeline.
    public struct AlignedEntry: Equatable, Sendable {
        public let time: Double
        public let side: Side
        public let entry: TraceEntry

        public init(time: Double, side: Side, entry: TraceEntry) {
            self.time = time
            self.side = side
            self.entry = entry
        }
    }

    /// How a client status counts for outage accounting.
    public enum StatusClass: Equatable, Sendable {
        case online
        case notOnline
        /// The session was stopped by the user; neither online nor an outage.
        case stopped
    }

    /// The first layer seen failing around an outage, judged from event order.
    public enum FailureLayer: String, Equatable, Sendable {
        /// BLE control: `controlRecovering`, `offline(controlLost)`, Bluetooth not powered on.
        case control
        /// The data link: `dataLinkFailed`, `offline(dataPathFailed|transportUnavailable|cableDetached)`,
        /// listener or browser failure.
        case dataLink
        /// The gateway's cellular egress: `cellular` unavailable, `offline(noCellular)`.
        case cellular
        /// Indicators from more than one layer share the earliest time.
        case ambiguous
        /// No failure indicator in the search window.
        case unknown
    }

    public enum OutageEnd: String, Equatable, Sendable {
        case recovered
        case stoppedByUser
        /// Still out when observation ended: a censored sample, not a reconnect time.
        case observationEnded
    }

    public struct Outage: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let endReason: OutageEnd
        public let firstFailure: FailureLayer
        /// The earliest failure indicator, if any.
        public let firstFailureEvent: AlignedEntry?
        /// Seconds from recovery to the first data event (see `Options.firstDataKinds`),
        /// before the next outage or the end of observation. Nil if none was seen or not recovered.
        public let timeToFirstData: Double?
        /// The gateway's last lifecycle name at or before the outage started.
        public let gatewayLifecycleAtStart: String?

        public var duration: Double { end - start }

        public init(start: Double, end: Double, endReason: OutageEnd, firstFailure: FailureLayer,
                    firstFailureEvent: AlignedEntry?, timeToFirstData: Double?, gatewayLifecycleAtStart: String?) {
            self.start = start
            self.end = end
            self.endReason = endReason
            self.firstFailure = firstFailure
            self.firstFailureEvent = firstFailureEvent
            self.timeToFirstData = timeToFirstData
            self.gatewayLifecycleAtStart = gatewayLifecycleAtStart
        }
    }

    public struct DurationSummary: Equatable, Sendable {
        public let count: Int
        public let median: Double?
        /// Nearest-rank p95; nil when `count` is below the threshold used.
        public let p95: Double?
        public let minimum: Double?
        public let maximum: Double?

        public init(count: Int, median: Double?, p95: Double?, minimum: Double?, maximum: Double?) {
            self.count = count
            self.median = median
            self.p95 = p95
            self.minimum = minimum
            self.maximum = maximum
        }

        public static let methodDescription =
            "median: middle value (mean of the two middle values for even n); p95: nearest rank ceil(0.95 n) on the sorted sample, reported only at or above the sample threshold; otherwise minimum and maximum"
    }

    public struct Options: Equatable, Sendable {
        /// Seconds added to every gateway time to place it on the client timeline.
        public var gatewayOffset: Double = 0
        /// End of observation on the client timeline. Default: the last client entry.
        public var observationEnd: Double?
        /// How far before an outage starts to look for the first failure indicator.
        /// Never reaches back past the previous outage's end.
        public var failureLookback: Double = 10
        /// Entry kinds that show application data moving after recovery. A `resume`
        /// entry counts only with a non-zero stream count.
        public var firstDataKinds: Set<String> = ["resume"]
        /// Fewest samples for which a p95 is reported.
        public var minimumSamplesForP95 = 20

        public init() {}
    }

    public struct Report: Equatable, Sendable {
        public let clientMalformedLines: Int
        public let gatewayMalformedLines: Int
        public let clientOutOfOrderLines: Int
        public let gatewayOutOfOrderLines: Int
        public let outages: [Outage]
        /// Over recovered outages only.
        public let reconnect: DurationSummary
        /// Over recovered outages that saw a first data event.
        public let firstData: DurationSummary
        public let totalOnlineTime: Double
        /// From the first client entry to the end of observation.
        public let observedTime: Double
        public let timeline: [AlignedEntry]

        public var outageCount: Int { outages.count }
        public var recoveredCount: Int { outages.filter { $0.endReason == .recovered }.count }
        public var censoredCount: Int { outages.filter { $0.endReason != .recovered }.count }
    }

    // MARK: - Parsing and alignment

    public static func parse(jsonLines: String) -> ParsedTrace {
        let decoder = JSONDecoder()
        var parsed: [(index: Int, entry: TraceEntry)] = []
        var malformed = 0
        var outOfOrder = 0
        var latest = -Double.infinity
        for line in jsonLines.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let entry = try? decoder.decode(TraceEntry.self, from: Data(trimmed.utf8)),
                  entry.t.isFinite, entry.t >= 0 else {
                malformed += 1
                continue
            }
            if entry.t < latest { outOfOrder += 1 }
            latest = max(latest, entry.t)
            parsed.append((index: parsed.count, entry: entry))
        }
        let sorted = parsed.sorted { ($0.entry.t, $0.index) < ($1.entry.t, $1.index) }
        return ParsedTrace(entries: sorted.map { $0.entry }, malformedLines: malformed, outOfOrderLines: outOfOrder)
    }

    /// Merges both traces onto the client timeline. Equal times order client before
    /// gateway, then file order.
    public static func align(client: ParsedTrace, gateway: ParsedTrace?, gatewayOffset: Double) -> [AlignedEntry] {
        var merged: [(time: Double, side: Int, index: Int, entry: AlignedEntry)] = []
        for (index, entry) in client.entries.enumerated() {
            merged.append((time: entry.t, side: 0, index: index, entry: AlignedEntry(time: entry.t, side: .client, entry: entry)))
        }
        if let gateway = gateway {
            for (index, entry) in gateway.entries.enumerated() {
                let time = entry.t + gatewayOffset
                merged.append((time: time, side: 1, index: index, entry: AlignedEntry(time: time, side: .gateway, entry: entry)))
            }
        }
        merged.sort { ($0.time, $0.side, $0.index) < ($1.time, $1.side, $1.index) }
        return merged.map { $0.entry }
    }

    /// Estimates the gateway offset from one event both ends record, such as
    /// `dataLinkReady` / `peerWiFi` on first link establishment: the first matching client
    /// time minus the first matching gateway time. The true skew between the two
    /// recordings (at least one link latency) is the uncertainty; record it with the result.
    public static func estimateOffset(client: ParsedTrace, gateway: ParsedTrace, kind: String, value: String) -> Double? {
        guard let c = client.entries.first(where: { $0.kind == kind && $0.value == value }),
              let g = gateway.entries.first(where: { $0.kind == kind && $0.value == value }) else { return nil }
        return c.t - g.t
    }

    // MARK: - Classification

    public static func statusClass(_ value: String) -> StatusClass {
        if value == "stopped" { return .stopped }
        if value.hasPrefix("online(") { return .online }
        if value.hasPrefix("controlRecovering(") && !value.hasPrefix("controlRecovering(none") { return .online }
        return .notOnline
    }

    /// The layer an entry shows failing, if it is a failure indicator.
    public static func failureLayer(of entry: TraceEntry) -> FailureLayer? {
        switch entry.kind {
        case "status":
            let v = entry.value
            if v.hasPrefix("controlRecovering(") || v == "offline(controlLost)" || v.hasPrefix("bluetoothUnavailable(") {
                return .control
            }
            if v.hasPrefix("offline(dataPathFailed") || v.hasPrefix("offline(transportUnavailable") || v == "offline(cableDetached)" {
                return .dataLink
            }
            if v == "offline(noCellular)" { return .cellular }
            return nil
        case "bluetooth":
            return entry.value == "poweredOn" || entry.value == "unknown" ? nil : .control
        case "dataLinkFailed":
            return .dataLink
        case "lifecycle":
            return entry.value == "listenerFailed" || entry.value == "browserFailed" ? .dataLink : nil
        case "cellular":
            return entry.value == "unavailable" ? .cellular : nil
        default:
            return nil
        }
    }

    // MARK: - Statistics

    public static func summarize(_ durations: [Double], minimumSamplesForP95: Int = 20) -> DurationSummary {
        let sorted = durations.filter { $0.isFinite }.sorted()
        let n = sorted.count
        guard n > 0 else { return DurationSummary(count: 0, median: nil, p95: nil, minimum: nil, maximum: nil) }
        let median = n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        var p95: Double?
        if n >= max(1, minimumSamplesForP95) {
            let rank = (95 * n + 99) / 100   // ceil(0.95 n) in integer arithmetic
            p95 = sorted[min(max(rank, 1), n) - 1]
        }
        return DurationSummary(count: n, median: median, p95: p95, minimum: sorted.first, maximum: sorted.last)
    }

    // MARK: - Analysis

    public static func analyze(clientJSONLines: String, gatewayJSONLines: String?, options: Options = Options()) -> Report {
        analyze(client: parse(jsonLines: clientJSONLines),
                gateway: gatewayJSONLines.map { parse(jsonLines: $0) },
                options: options)
    }

    public static func analyze(client: ParsedTrace, gateway: ParsedTrace?, options: Options = Options()) -> Report {
        let timeline = align(client: client, gateway: gateway, gatewayOffset: options.gatewayOffset)
        guard let first = client.entries.first, let last = client.entries.last else {
            let empty = summarize([], minimumSamplesForP95: options.minimumSamplesForP95)
            return Report(clientMalformedLines: client.malformedLines, gatewayMalformedLines: gateway?.malformedLines ?? 0,
                          clientOutOfOrderLines: client.outOfOrderLines, gatewayOutOfOrderLines: gateway?.outOfOrderLines ?? 0,
                          outages: [], reconnect: empty, firstData: empty, totalOnlineTime: 0, observedTime: 0,
                          timeline: timeline)
        }
        let start = first.t
        let end = max(start, options.observationEnd ?? last.t)

        // Pass 1: online time and raw outage intervals from client status.
        var online = 0.0
        var onlineSince: Double?
        var outageStart: Double?
        var raw: [(start: Double, end: Double, reason: OutageEnd)] = []
        for entry in client.entries where entry.kind == "status" && entry.t <= end {
            switch statusClass(entry.value) {
            case .online:
                if onlineSince == nil { onlineSince = entry.t }
                if let s = outageStart {
                    raw.append((start: s, end: entry.t, reason: .recovered))
                    outageStart = nil
                }
            case .notOnline:
                if let since = onlineSince {
                    online += entry.t - since
                    onlineSince = nil
                    outageStart = entry.t
                }
            case .stopped:
                if let since = onlineSince {
                    online += entry.t - since
                    onlineSince = nil
                }
                if let s = outageStart {
                    raw.append((start: s, end: entry.t, reason: .stoppedByUser))
                    outageStart = nil
                }
            }
        }
        if let since = onlineSince { online += end - since }
        if let s = outageStart { raw.append((start: s, end: end, reason: .observationEnded)) }

        // Pass 2: first failing layer, lifecycle and first data for each outage.
        var outages: [Outage] = []
        for (i, o) in raw.enumerated() {
            var windowStart = o.start - options.failureLookback
            if i > 0 { windowStart = max(windowStart, raw[i - 1].end) }
            var earliest: AlignedEntry?
            var layers: Set<FailureLayer> = []
            for item in timeline where item.time >= windowStart && item.time <= o.end {
                guard let layer = failureLayer(of: item.entry) else { continue }
                if let e = earliest {
                    if item.time > e.time { break }
                    layers.insert(layer)
                } else {
                    earliest = item
                    layers.insert(layer)
                }
            }
            let layer: FailureLayer
            if earliest == nil {
                layer = .unknown
            } else if layers.count > 1 {
                layer = .ambiguous
            } else {
                layer = layers.first ?? .unknown
            }

            let lifecycle = timeline.last(where: { $0.side == .gateway && $0.entry.kind == "lifecycle" && $0.time <= o.start })?.entry.value

            var firstData: Double?
            if o.reason == .recovered {
                let limit = i + 1 < raw.count ? raw[i + 1].start : end
                if let hit = timeline.first(where: { item in
                    item.time >= o.end && item.time <= limit && isDataEvent(item.entry, kinds: options.firstDataKinds)
                }) {
                    firstData = hit.time - o.end
                }
            }

            outages.append(Outage(start: o.start, end: o.end, endReason: o.reason, firstFailure: layer,
                                  firstFailureEvent: earliest, timeToFirstData: firstData,
                                  gatewayLifecycleAtStart: lifecycle))
        }

        let reconnect = summarize(outages.filter { $0.endReason == .recovered }.map(\.duration),
                                  minimumSamplesForP95: options.minimumSamplesForP95)
        let firstData = summarize(outages.compactMap(\.timeToFirstData),
                                  minimumSamplesForP95: options.minimumSamplesForP95)
        return Report(clientMalformedLines: client.malformedLines, gatewayMalformedLines: gateway?.malformedLines ?? 0,
                      clientOutOfOrderLines: client.outOfOrderLines, gatewayOutOfOrderLines: gateway?.outOfOrderLines ?? 0,
                      outages: outages, reconnect: reconnect, firstData: firstData,
                      totalOnlineTime: online, observedTime: end - start, timeline: timeline)
    }

    static func isDataEvent(_ entry: TraceEntry, kinds: Set<String>) -> Bool {
        guard kinds.contains(entry.kind) else { return false }
        if entry.kind == "resume" { return (Int(entry.value) ?? 0) > 0 }
        return true
    }
}
