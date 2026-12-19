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

// MARK: - BLE flow (T1.4)

/// T1.4 / B2.2: what one trace's `bleFlow`, `bleGrants`, `creditMode`, `pathAccepted` and
/// `path` entries say about its BLE link and its data-link path checks.
///
/// Counters are cumulative per BLE link and restart from zero when the endpoint resets, so a
/// counter that goes down starts a new baseline: the increase is counted from zero, as
/// `DemandMeter` does. Totals count the first sample from zero too (the counters start at zero
/// when the link starts); if the recorder dropped its oldest entries, bytes moved before the
/// first kept sample are attributed to it.
///
/// A run is a stretch of consecutive sample intervals in which data moved (sent or received).
/// `BLEFlowTraceGate` records one unchanged sample after each burst, so bursts separated by
/// more than its interval form separate runs.
/// Its first interval starts while the link may still have been idle and its last one ends
/// after data stopped, so sustained rates use only the run's interior intervals (all but the
/// first and the last), and need at least three intervals. Rates are payload bytes of the BLE
/// flow layer, which carries the sealed data-link records, not application bytes.
extension TraceAnalysis {
    /// Figures of one `bleFlow` entry.
    public struct BLEFlowFigures: Equatable, Sendable {
        public let sent: UInt64
        public let received: UInt64
        public let queued: UInt64
        public let oldestQueuedAge: Double
        public let stalls: UInt64
        public let stalled: Bool

        public init(sent: UInt64, received: UInt64, queued: UInt64, oldestQueuedAge: Double, stalls: UInt64, stalled: Bool) {
            self.sent = sent
            self.received = received
            self.queued = queued
            self.oldestQueuedAge = oldestQueuedAge
            self.stalls = stalls
            self.stalled = stalled
        }
    }

    /// Figures of one `bleGrants` entry.
    public struct BLEGrantFigures: Equatable, Sendable {
        public let grantsSent: UInt64
        public let grantsReceived: UInt64
        public let controlBytesSent: UInt64
        public let controlBytesReceived: UInt64

        public init(grantsSent: UInt64, grantsReceived: UInt64, controlBytesSent: UInt64, controlBytesReceived: UInt64) {
            self.grantsSent = grantsSent
            self.grantsReceived = grantsReceived
            self.controlBytesSent = controlBytesSent
            self.controlBytesReceived = controlBytesReceived
        }
    }

    /// One stretch of moving data on one side.
    public struct BLEFlowRun: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let bytesSent: UInt64
        public let bytesReceived: UInt64
        /// Intervals of the run, and interior intervals with a positive duration.
        public let intervals: Int
        public let interiorIntervals: Int
        /// Payload bytes per second over the interior intervals; nil with none.
        public let sustainedSendRate: Double?
        public let sustainedReceiveRate: Double?
        /// Nil unless every sample of the run had its `bleGrants` entry.
        public let grantsSent: UInt64?
        public let grantsReceived: UInt64?
        public let controlBytesSent: UInt64?
        public let controlBytesReceived: UInt64?
        public let creditStalls: UInt64
        public let peakQueuedBytes: UInt64
        public let peakOldestQueuedAge: Double

        public var duration: Double { end - start }

        public init(start: Double, end: Double, bytesSent: UInt64, bytesReceived: UInt64,
                    intervals: Int, interiorIntervals: Int,
                    sustainedSendRate: Double?, sustainedReceiveRate: Double?,
                    grantsSent: UInt64?, grantsReceived: UInt64?,
                    controlBytesSent: UInt64?, controlBytesReceived: UInt64?,
                    creditStalls: UInt64, peakQueuedBytes: UInt64, peakOldestQueuedAge: Double) {
            self.start = start
            self.end = end
            self.bytesSent = bytesSent
            self.bytesReceived = bytesReceived
            self.intervals = intervals
            self.interiorIntervals = interiorIntervals
            self.sustainedSendRate = sustainedSendRate
            self.sustainedReceiveRate = sustainedReceiveRate
            self.grantsSent = grantsSent
            self.grantsReceived = grantsReceived
            self.controlBytesSent = controlBytesSent
            self.controlBytesReceived = controlBytesReceived
            self.creditStalls = creditStalls
            self.peakQueuedBytes = peakQueuedBytes
            self.peakOldestQueuedAge = peakOldestQueuedAge
        }
    }

    /// One side's BLE flow and path entries.
    public struct BLEFlowSide: Equatable, Sendable {
        public let side: Side
        /// `bleFlow` entries used.
        public let samples: Int
        /// Flow entries (`bleFlow`, `bleGrants`, `creditMode`, `pathAccepted`) whose value did
        /// not parse, and `bleGrants` entries with no `bleFlow` entry at the same time.
        public let unusableEntries: Int
        public let counterResets: Int
        /// `creditMode` values in time order, repeats in a row collapsed.
        public let creditModes: [String]
        public let bytesSent: UInt64
        public let bytesReceived: UInt64
        public let grantsSent: UInt64
        public let grantsReceived: UInt64
        public let controlBytesSent: UInt64
        public let controlBytesReceived: UInt64
        public let creditStalls: UInt64
        public let peakQueuedBytes: UInt64
        public let peakOldestQueuedAge: Double
        public let runs: [BLEFlowRun]
        /// `pathAccepted` and `path` (refused) entries, in time order.
        public let paths: [AlignedEntry]

        public init(side: Side, samples: Int, unusableEntries: Int, counterResets: Int, creditModes: [String],
                    bytesSent: UInt64, bytesReceived: UInt64, grantsSent: UInt64, grantsReceived: UInt64,
                    controlBytesSent: UInt64, controlBytesReceived: UInt64, creditStalls: UInt64,
                    peakQueuedBytes: UInt64, peakOldestQueuedAge: Double, runs: [BLEFlowRun], paths: [AlignedEntry]) {
            self.side = side
            self.samples = samples
            self.unusableEntries = unusableEntries
            self.counterResets = counterResets
            self.creditModes = creditModes
            self.bytesSent = bytesSent
            self.bytesReceived = bytesReceived
            self.grantsSent = grantsSent
            self.grantsReceived = grantsReceived
            self.controlBytesSent = controlBytesSent
            self.controlBytesReceived = controlBytesReceived
            self.creditStalls = creditStalls
            self.peakQueuedBytes = peakQueuedBytes
            self.peakOldestQueuedAge = peakOldestQueuedAge
            self.runs = runs
            self.paths = paths
        }

        /// True when the side holds no flow, credit-mode or path entry at all.
        public var isEmpty: Bool { samples == 0 && creditModes.isEmpty && paths.isEmpty && unusableEntries == 0 }
    }

    // MARK: Parsing flow values

    /// A decimal count of at most 20 digits after `prefix`, or nil.
    static func flowCount<S: StringProtocol>(_ text: S, prefix: String) -> UInt64? {
        guard text.hasPrefix(prefix) else { return nil }
        return plainCount(text.dropFirst(prefix.count))
    }

    static func plainCount<S: StringProtocol>(_ digits: S) -> UInt64? {
        guard !digits.isEmpty, digits.count <= 20,
              digits.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else { return nil }
        return UInt64(String(digits))
    }

    /// Two counts written as `a/b` after `prefix`.
    static func flowPair<S: StringProtocol>(_ text: S, prefix: String) -> (UInt64, UInt64)? {
        guard text.hasPrefix(prefix) else { return nil }
        let pair = text.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard pair.count == 2, let a = plainCount(pair[0]), let b = plainCount(pair[1]) else { return nil }
        return (a, b)
    }

    /// Parses `tx N, rx N, queue N, age A s, stalls N[, stalled]`, as `TraceRecorder` writes it.
    public static func parseBLEFlow(_ value: String) -> BLEFlowFigures? {
        let parts = value.components(separatedBy: ", ")
        guard parts.count == 5 || (parts.count == 6 && parts[5] == "stalled"),
              let sent = flowCount(parts[0], prefix: "tx "),
              let received = flowCount(parts[1], prefix: "rx "),
              let queued = flowCount(parts[2], prefix: "queue "),
              let stalls = flowCount(parts[4], prefix: "stalls "),
              parts[3].hasPrefix("age "), parts[3].hasSuffix(" s") else { return nil }
        let ageText = parts[3].dropFirst("age ".count).dropLast(" s".count)
        guard !ageText.isEmpty, ageText.count <= 24,
              ageText.unicodeScalars.allSatisfy({ ($0.value >= 48 && $0.value <= 57) || $0 == "." }),
              let age = Double(String(ageText)), age.isFinite, age >= 0 else { return nil }
        return BLEFlowFigures(sent: sent, received: received, queued: queued, oldestQueuedAge: age,
                              stalls: stalls, stalled: parts.count == 6)
    }

    /// Parses `grants tx/rx A/B, control bytes tx/rx C/D`.
    public static func parseBLEGrants(_ value: String) -> BLEGrantFigures? {
        let parts = value.components(separatedBy: ", ")
        guard parts.count == 2,
              let grants = flowPair(parts[0], prefix: "grants tx/rx "),
              let control = flowPair(parts[1], prefix: "control bytes tx/rx ") else { return nil }
        return BLEGrantFigures(grantsSent: grants.0, grantsReceived: grants.1,
                               controlBytesSent: control.0, controlBytesReceived: control.1)
    }

    /// The credit-mode names `TraceRecorder.creditModeName` writes.
    public static let creditModeNames: Set<String> = ["awaiting", "sealed", "plaintext"]

    /// Whether a `pathAccepted` or `path` value is `<ObservedPath> for <TransportKind>`.
    public static func isPathValue(_ value: String) -> Bool {
        let parts = value.components(separatedBy: " for ")
        return parts.count == 2 && ObservedPath(rawValue: parts[0]) != nil && TransportKind(rawValue: parts[1]) != nil
    }

    // MARK: Summarizing one side

    static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    /// The increase from `previous` to `current`, counting from zero after a reset.
    static func counterDelta(_ previous: UInt64?, _ current: UInt64) -> UInt64 {
        guard let previous = previous else { return current }
        return current >= previous ? current - previous : current
    }

    private struct FlowPoint {
        let time: Double
        let rawTime: Double
        let flow: BLEFlowFigures
        var grants: BLEGrantFigures?
    }

    /// Summarizes one side's flow and path entries. `offset` is added to every time (the
    /// gateway offset for an aligned iPhone trace, otherwise 0); entries whose shifted time is
    /// after `end`, when given, are left out.
    public static func bleFlow(of trace: ParsedTrace, side: Side, offset: Double = 0, end: Double? = nil) -> BLEFlowSide {
        var points: [FlowPoint] = []
        var unusable = 0
        var modes: [String] = []
        var paths: [AlignedEntry] = []
        for entry in trace.entries {
            let time = entry.t + offset
            if let end = end, time > end { continue }
            switch entry.kind {
            case "bleFlow":
                if let flow = parseBLEFlow(entry.value) {
                    points.append(FlowPoint(time: time, rawTime: entry.t, flow: flow, grants: nil))
                } else {
                    unusable += 1
                }
            case "bleGrants":
                if let grants = parseBLEGrants(entry.value), let last = points.last,
                   last.rawTime == entry.t, last.grants == nil {
                    points[points.count - 1].grants = grants
                } else {
                    unusable += 1
                }
            case "creditMode":
                if creditModeNames.contains(entry.value) {
                    if modes.last != entry.value { modes.append(entry.value) }
                } else {
                    unusable += 1
                }
            case "pathAccepted", "path":
                if isPathValue(entry.value) {
                    paths.append(AlignedEntry(time: time, side: side, entry: entry))
                } else if entry.kind == "pathAccepted" {
                    unusable += 1
                }
            default:
                break
            }
        }

        // Per-sample increases. Grant increases are from the last sample that had grants.
        var dSent: [UInt64] = []
        var dReceived: [UInt64] = []
        var dStalls: [UInt64] = []
        var dGrantsSent: [UInt64?] = []
        var dGrantsReceived: [UInt64?] = []
        var dControlSent: [UInt64?] = []
        var dControlReceived: [UInt64?] = []
        var resets = 0
        var previous: BLEFlowFigures?
        var previousGrants: BLEGrantFigures?
        for point in points {
            let f = point.flow
            if let p = previous, f.sent < p.sent || f.received < p.received { resets += 1 }
            dSent.append(counterDelta(previous?.sent, f.sent))
            dReceived.append(counterDelta(previous?.received, f.received))
            dStalls.append(counterDelta(previous?.stalls, f.stalls))
            previous = f
            if let g = point.grants {
                dGrantsSent.append(counterDelta(previousGrants?.grantsSent, g.grantsSent))
                dGrantsReceived.append(counterDelta(previousGrants?.grantsReceived, g.grantsReceived))
                dControlSent.append(counterDelta(previousGrants?.controlBytesSent, g.controlBytesSent))
                dControlReceived.append(counterDelta(previousGrants?.controlBytesReceived, g.controlBytesReceived))
                previousGrants = g
            } else {
                dGrantsSent.append(nil)
                dGrantsReceived.append(nil)
                dControlSent.append(nil)
                dControlReceived.append(nil)
            }
        }

        func total(_ values: [UInt64]) -> UInt64 { values.reduce(UInt64(0)) { saturatingAdd($0, $1) } }
        func totalKnown(_ values: [UInt64?]) -> UInt64 { values.reduce(UInt64(0)) { saturatingAdd($0, $1 ?? 0) } }

        // Runs: maximal stretches of intervals (i-1, i), i >= 1, in which data moved.
        var runs: [BLEFlowRun] = []
        var i = 1
        while i < points.count {
            guard dSent[i] > 0 || dReceived[i] > 0 else {
                i += 1
                continue
            }
            let first = i
            while i + 1 < points.count && (dSent[i + 1] > 0 || dReceived[i + 1] > 0) { i += 1 }
            let last = i
            runs.append(makeRun(points: points, first: first, last: last, dSent: dSent, dReceived: dReceived,
                                dStalls: dStalls, dGrantsSent: dGrantsSent, dGrantsReceived: dGrantsReceived,
                                dControlSent: dControlSent, dControlReceived: dControlReceived))
            i += 1
        }

        return BLEFlowSide(side: side, samples: points.count, unusableEntries: unusable, counterResets: resets,
                           creditModes: modes, bytesSent: total(dSent), bytesReceived: total(dReceived),
                           grantsSent: totalKnown(dGrantsSent), grantsReceived: totalKnown(dGrantsReceived),
                           controlBytesSent: totalKnown(dControlSent), controlBytesReceived: totalKnown(dControlReceived),
                           creditStalls: total(dStalls),
                           peakQueuedBytes: points.map { $0.flow.queued }.max() ?? 0,
                           peakOldestQueuedAge: points.map { $0.flow.oldestQueuedAge }.max() ?? 0,
                           runs: runs, paths: paths)
    }

    private static func makeRun(points: [FlowPoint], first: Int, last: Int,
                                dSent: [UInt64], dReceived: [UInt64], dStalls: [UInt64],
                                dGrantsSent: [UInt64?], dGrantsReceived: [UInt64?],
                                dControlSent: [UInt64?], dControlReceived: [UInt64?]) -> BLEFlowRun {
        let range = first...last
        var sent: UInt64 = 0
        var received: UInt64 = 0
        var stalls: UInt64 = 0
        for k in range {
            sent = saturatingAdd(sent, dSent[k])
            received = saturatingAdd(received, dReceived[k])
            stalls = saturatingAdd(stalls, dStalls[k])
        }
        // Interior intervals: all but the run's first and last, with a positive duration.
        var interiorSent = 0.0
        var interiorReceived = 0.0
        var interiorTime = 0.0
        var interior = 0
        if last - first >= 2 {
            for k in (first + 1)...(last - 1) {
                let duration = points[k].time - points[k - 1].time
                guard duration > 0, duration.isFinite else { continue }
                interior += 1
                interiorTime += duration
                interiorSent += Double(dSent[k])
                interiorReceived += Double(dReceived[k])
            }
        }
        let haveTime = interior > 0 && interiorTime > 0
        // Grant figures only when the sample opening the run and every sample in it had grants.
        let complete = points[(first - 1)...last].allSatisfy { $0.grants != nil }
        func sum(_ values: [UInt64?]) -> UInt64? {
            guard complete else { return nil }
            return range.reduce(UInt64(0)) { saturatingAdd($0, values[$1] ?? 0) }
        }
        let window = points[(first - 1)...last]
        return BLEFlowRun(start: points[first - 1].time, end: points[last].time,
                          bytesSent: sent, bytesReceived: received,
                          intervals: last - first + 1, interiorIntervals: interior,
                          sustainedSendRate: haveTime ? interiorSent / interiorTime : nil,
                          sustainedReceiveRate: haveTime ? interiorReceived / interiorTime : nil,
                          grantsSent: sum(dGrantsSent), grantsReceived: sum(dGrantsReceived),
                          controlBytesSent: sum(dControlSent), controlBytesReceived: sum(dControlReceived),
                          creditStalls: stalls,
                          peakQueuedBytes: window.map { $0.flow.queued }.max() ?? 0,
                          peakOldestQueuedAge: window.map { $0.flow.oldestQueuedAge }.max() ?? 0)
    }
}
