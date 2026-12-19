import Foundation

/// T1.3 / W2.2: evidence text from `TraceAnalysis` results, and the logic behind the
/// `topspot-trace` command-line tool, kept here so it is tested on every host.
///
/// Output is deterministic (fixed three-decimal seconds, fixed ordering, no clock or
/// file names) so the same traces always give the same report, ready to paste into a
/// sanitized `evidence/W2-run-<date>.md`.
///
/// Nothing is printed that the redacted trace does not already hold: times, counts, the
/// fixed event kinds and values `TraceRecorder` writes, and the experiment labels, which
/// are typed (`RecoveryExperiment.Strategy` and `.Lifecycle`) so free text cannot enter.
/// As defence in depth, every input line is screened before analysis: a line that looks
/// like it holds an IP address, host name, UUID, MAC address or long hex identifier, or
/// whose kind or value holds characters the recorder never writes, is refused, counted
/// by reason, and never shown. A plain device name without dots cannot be recognised by
/// pattern; the recorder's typed events are the first line of defence against those.
///
/// Statistics follow D14: nearest-rank percentiles only at `minimumSamplesForP95` (20)
/// or more samples; below that, only the range and the sample count are reported.
public enum TraceReport {
    // MARK: - Screening

    /// Why an input line was refused.
    public enum RejectionReason: String, CaseIterable, Equatable, Hashable, Sendable {
        case ipAddress
        case hostname
        case uuid
        case macAddress
        case longHexIdentifier
        /// A kind or value with characters, or a length, the recorder never writes.
        case unexpectedText
    }

    public struct Screened: Equatable, Sendable {
        /// Accepted lines, in file order, joined by "\n".
        public let acceptedJSONLines: String
        /// Non-empty input lines.
        public let lineCount: Int
        public let rejections: [RejectionReason: Int]

        public var rejectedCount: Int { rejections.values.reduce(0, +) }

        public init(acceptedJSONLines: String, lineCount: Int, rejections: [RejectionReason: Int]) {
            self.acceptedJSONLines = acceptedJSONLines
            self.lineCount = lineCount
            self.rejections = rejections
        }
    }

    /// Splits an export into lines and refuses any that look sensitive. Lines that are not
    /// a valid entry are passed on, so `TraceAnalysis.parse` counts them as malformed.
    public static func screen(jsonLines: String) -> Screened {
        let screener = Screener()
        let decoder = JSONDecoder()
        var accepted: [String] = []
        var count = 0
        var rejections: [RejectionReason: Int] = [:]
        for line in jsonLines.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            count += 1
            if let reason = screener.reason(forJSONLine: trimmed, decoder: decoder) {
                rejections[reason, default: 0] += 1
            } else {
                accepted.append(trimmed)
            }
        }
        return Screened(acceptedJSONLines: accepted.joined(separator: "\n"), lineCount: count, rejections: rejections)
    }

    /// The reason a trace line would be refused, or nil if it would be accepted.
    public static func rejectionReason(forLine line: String) -> RejectionReason? {
        Screener().reason(forJSONLine: line.trimmingCharacters(in: .whitespacesAndNewlines), decoder: JSONDecoder())
    }

    /// Compiled once per screening pass; no shared mutable or non-Sendable state.
    struct Screener {
        let patterns: [(RejectionReason, NSRegularExpression)]

        init() {
            func make(_ pattern: String) -> NSRegularExpression {
                // Fixed patterns, exercised by the tests; a typo must fail loudly there.
                try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            }
            patterns = [
                (.uuid, make(#"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)),
                (.macAddress, make(#"(?<![0-9a-f])[0-9a-f]{2}([-:])[0-9a-f]{2}(?:\1[0-9a-f]{2}){4}(?![0-9a-f])|(?<![0-9a-f.])[0-9a-f]{4}\.[0-9a-f]{4}\.[0-9a-f]{4}(?![0-9a-f.])"#)),
                (.ipAddress, make(#"(?<![0-9])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])"#)),
                (.ipAddress, make(#"::|(?<![0-9a-z])[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){2,7}(?![0-9a-z])"#)),
                (.hostname, make(#"(?<![a-z0-9-])(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9](?![a-z0-9-])"#)),
                (.longHexIdentifier, make(#"(?<![0-9a-z])(?=[0-9]*[a-f])[0-9a-f]{12,}(?![0-9a-z])"#)),
            ]
        }

        func reason(forText text: String) -> RejectionReason? {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for (reason, regex) in patterns where regex.firstMatch(in: text, options: [], range: range) != nil {
                return reason
            }
            return nil
        }

        func reason(forJSONLine line: String, decoder: JSONDecoder) -> RejectionReason? {
            if let reason = reason(forText: line) { return reason }
            // JSON escapes can hide text from the raw check, so check the decoded fields too.
            guard let entry = try? decoder.decode(TraceEntry.self, from: Data(line.utf8)) else { return nil }
            if let reason = reason(forText: entry.kind) ?? reason(forText: entry.value) { return reason }
            if !TraceReport.isSafeKind(entry.kind) || !TraceReport.isSafeValue(entry.value) { return .unexpectedText }
            return nil
        }
    }

    static func isAlphanumeric(_ c: Unicode.Scalar) -> Bool {
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9")
    }

    /// Kinds are short ASCII identifiers such as `status` or `dataLinkReady`.
    static func isSafeKind(_ kind: String) -> Bool {
        let scalars = Array(kind.unicodeScalars)
        guard let first = scalars.first, scalars.count <= 32 else { return false }
        guard (first >= "a" && first <= "z") || (first >= "A" && first <= "Z") else { return false }
        return scalars.allSatisfy(isAlphanumeric)
    }

    /// Values use only what `TraceRecorder` writes, such as `controlRecovering(none, attempt 1)`
    /// or `0 bytes, oldest 0.0 s`: ASCII letters, digits, space and `().,/+_-`.
    static func isSafeValue(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard scalars.count <= 96 else { return false }
        guard let first = scalars.first else { return true }
        guard isAlphanumeric(first) || first == "(" else { return false }
        let punctuation = Set(" ().,/+_-".unicodeScalars)
        return scalars.allSatisfy { isAlphanumeric($0) || punctuation.contains($0) }
    }

    // MARK: - One trial

    /// The variants a W2 trial may name: the control, then `Strategy.variants` in protocol order.
    public static let knownVariants: [RecoveryExperiment.Strategy] =
        [RecoveryExperiment.Strategy.control] + RecoveryExperiment.Strategy.variants

    /// A valid single-variable variant by its `token`, e.g. "control" or "hb15".
    public static func variant(named name: String) -> RecoveryExperiment.Strategy? {
        knownVariants.first { $0.token == name }
    }

    public static let unspecifiedLabel = "unspecified"

    public static func variantLabel(_ variant: RecoveryExperiment.Strategy?) -> String {
        variant?.token ?? unspecifiedLabel
    }

    public static func lifecycleLabel(_ lifecycle: RecoveryExperiment.Lifecycle?) -> String {
        lifecycle?.rawValue ?? unspecifiedLabel
    }

    /// Line counts for one trace file.
    public struct LineCounts: Equatable, Sendable {
        /// Non-empty lines in the file.
        public let lines: Int
        public let rejected: Int
        public let malformed: Int
        public let outOfOrder: Int

        public init(lines: Int, rejected: Int, malformed: Int, outOfOrder: Int) {
            self.lines = lines
            self.rejected = rejected
            self.malformed = malformed
            self.outOfOrder = outOfOrder
        }

        /// More than 1 % of lines malformed or refused (the procedure's reliability rule).
        public var isUnreliable: Bool { lines > 0 && (rejected + malformed) * 100 > lines }
    }

    /// Where the gateway offset came from.
    public enum OffsetSource: Equatable, Sendable {
        case supplied
        /// From the first `dataLinkReady` of this transport recorded on both ends.
        case estimated(TransportKind)
        /// An iPhone trace was given but shares no `dataLinkReady` event; analyzed without it.
        case unaligned
        /// No iPhone trace was given.
        case noGateway

        public var token: String {
            switch self {
            case .supplied: return "supplied"
            case .estimated(let kind): return "estimated(\(kind.rawValue))"
            case .unaligned: return "unaligned"
            case .noGateway: return "none"
            }
        }

        public init?(token: String) {
            switch token {
            case "supplied": self = .supplied
            case "unaligned": self = .unaligned
            case "none": self = .noGateway
            default:
                guard token.hasPrefix("estimated("), token.hasSuffix(")") else { return nil }
                let inner = String(token.dropFirst("estimated(".count).dropLast())
                guard let kind = TransportKind(rawValue: inner) else { return nil }
                self = .estimated(kind)
            }
        }
    }

    public struct Trial: Equatable, Sendable {
        public let variant: RecoveryExperiment.Strategy?
        public let lifecycle: RecoveryExperiment.Lifecycle?
        /// The offset used, or nil when the iPhone trace was not used.
        public let offset: Double?
        public let offsetSource: OffsetSource
        public let options: TraceAnalysis.Options
        public let client: LineCounts
        public let clientRejections: [RejectionReason: Int]
        public let gateway: LineCounts?
        public let gatewayRejections: [RejectionReason: Int]
        public let analysis: TraceAnalysis.Report
        /// T1.4: the Mac's BLE flow, credit-mode and path entries, on the Mac timeline.
        public let clientFlow: TraceAnalysis.BLEFlowSide
        /// The iPhone's, on the Mac timeline when an offset was used, otherwise on the
        /// iPhone's own clock; nil when no iPhone trace was given.
        public let gatewayFlow: TraceAnalysis.BLEFlowSide?

        public var isUnreliable: Bool { client.isUnreliable || (gateway?.isUnreliable ?? false) }
        /// True when at least one Mac entry survived screening and parsing.
        public var hasClientEntries: Bool { analysis.timeline.contains { $0.side == .client } }
    }

    /// Screens and analyzes one trial. With no `offset`, the offset is estimated from the
    /// first `dataLinkReady` both ends record; if there is none, the iPhone trace is not
    /// used for alignment (procedure, "Align", step 3) but its lines are still counted.
    public static func analyzeTrial(clientJSONLines: String,
                                    gatewayJSONLines: String?,
                                    variant: RecoveryExperiment.Strategy? = nil,
                                    lifecycle: RecoveryExperiment.Lifecycle? = nil,
                                    offset: Double? = nil,
                                    observationEnd: Double? = nil) -> Trial {
        let clientScreen = screen(jsonLines: clientJSONLines)
        let client = TraceAnalysis.parse(jsonLines: clientScreen.acceptedJSONLines)
        let gatewayScreen = gatewayJSONLines.map { screen(jsonLines: $0) }
        let gateway = gatewayScreen.map { TraceAnalysis.parse(jsonLines: $0.acceptedJSONLines) }

        var source = OffsetSource.noGateway
        var used: Double?
        if let gateway = gateway {
            if let offset = offset, offset.isFinite {
                source = .supplied
                used = offset
            } else if offset == nil, let estimate = estimateOffset(client: client, gateway: gateway) {
                source = .estimated(estimate.kind)
                used = estimate.offset
            } else {
                source = .unaligned
            }
        }

        var options = TraceAnalysis.Options()
        options.gatewayOffset = used ?? 0
        if let end = observationEnd, end.isFinite { options.observationEnd = end }
        let analysis = TraceAnalysis.analyze(client: client, gateway: used == nil ? nil : gateway, options: options)
        // Flow figures need no alignment, so an unaligned iPhone trace still gives its own,
        // on its own clock; only an aligned one is cut at the observation end.
        let clientFlow = TraceAnalysis.bleFlow(of: client, side: .client, end: options.observationEnd)
        let gatewayFlow = gateway.map {
            TraceAnalysis.bleFlow(of: $0, side: .gateway, offset: used ?? 0, end: used == nil ? nil : options.observationEnd)
        }

        let clientCounts = LineCounts(lines: clientScreen.lineCount, rejected: clientScreen.rejectedCount,
                                      malformed: client.malformedLines, outOfOrder: client.outOfOrderLines)
        var gatewayCounts: LineCounts?
        if let screened = gatewayScreen, let parsed = gateway {
            gatewayCounts = LineCounts(lines: screened.lineCount, rejected: screened.rejectedCount,
                                       malformed: parsed.malformedLines, outOfOrder: parsed.outOfOrderLines)
        }
        return Trial(variant: variant, lifecycle: lifecycle, offset: used, offsetSource: source, options: options,
                     client: clientCounts, clientRejections: clientScreen.rejections,
                     gateway: gatewayCounts, gatewayRejections: gatewayScreen?.rejections ?? [:],
                     analysis: analysis, clientFlow: clientFlow, gatewayFlow: gatewayFlow)
    }

    /// The first transport, in the Mac's order, whose `dataLinkReady` both ends recorded.
    static func estimateOffset(client: TraceAnalysis.ParsedTrace,
                               gateway: TraceAnalysis.ParsedTrace) -> (kind: TransportKind, offset: Double)? {
        var tried: Set<TransportKind> = []
        for entry in client.entries where entry.kind == "dataLinkReady" {
            guard let kind = TransportKind(rawValue: entry.value), !tried.contains(kind) else { continue }
            tried.insert(kind)
            if let offset = TraceAnalysis.estimateOffset(client: client, gateway: gateway,
                                                         kind: "dataLinkReady", value: kind.rawValue),
               offset.isFinite {
                return (kind: kind, offset: offset)
            }
        }
        return nil
    }

    // MARK: - Formatting

    /// Fixed-point text with round-half-away-from-zero; "n/a" when not finite or huge.
    public static func fixed(_ value: Double, decimals: Int = 3) -> String {
        guard value.isFinite, abs(value) < 1e12, (0...6).contains(decimals) else { return "n/a" }
        var scale = 1.0
        var factor: Int64 = 1
        for _ in 0..<decimals {
            scale *= 10
            factor *= 10
        }
        let scaled = (value * scale).rounded()
        let magnitude = Int64(abs(scaled))
        let sign = scaled < 0 && magnitude != 0 ? "-" : ""
        guard decimals > 0 else { return "\(sign)\(magnitude)" }
        var fraction = String(magnitude % factor)
        while fraction.count < decimals { fraction = "0" + fraction }
        return "\(sign)\(magnitude / factor).\(fraction)"
    }

    static func seconds(_ value: Double) -> String { fixed(value, decimals: 3) }

    static func percent(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "n/a" }
        return fixed(part / whole * 100, decimals: 1) + " %"
    }

    /// D14: percentiles only at the threshold or above; below it the range alone.
    static func statistic(_ summary: TraceAnalysis.DurationSummary, threshold: Int) -> String {
        guard summary.count > 0, let low = summary.minimum, let high = summary.maximum else { return "no samples" }
        let range = "\(seconds(low)) to \(seconds(high)) s"
        if summary.count >= threshold, let median = summary.median, let p95 = summary.p95 {
            return "median \(seconds(median)) s, p95 \(seconds(p95)) s, range \(range)"
        }
        return "\(range); below \(threshold) samples, range only"
    }

    static func sideName(_ side: TraceAnalysis.Side) -> String {
        side == .client ? "Mac" : "iPhone"
    }

    /// Trace-derived text that passed screening, shown as code so Markdown cannot reinterpret it.
    static func code(_ text: String) -> String {
        isSafeValue(text) && !text.isEmpty ? "`\(text)`" : "(withheld)"
    }

    // MARK: - Markdown for one trial

    public static func markdown(_ trial: Trial) -> String {
        let a = trial.analysis
        let threshold = trial.options.minimumSamplesForP95
        let variant = variantLabel(trial.variant)
        let lifecycle = lifecycleLabel(trial.lifecycle)
        var out: [String] = []
        out.append("# Trace report · \(lifecycle) · \(variant)")
        out.append("")
        out.append("Written by `topspot-trace` from redacted trace exports. It holds only times, counts and the fixed event names those traces record. Refused lines are counted, never shown.")
        out.append("")
        out.append("## Run")
        out.append("")
        out.append("| Item | Value |")
        out.append("|---|---|")
        out.append("| Variant | `\(variant)` |")
        out.append("| Lifecycle | `\(lifecycle)` |")
        if let strategy = trial.variant, strategy.changedVariables.count > 1 {
            out.append("| Variant check | changes more than one variable; not a valid W2 variant |")
        }
        out.append("| Gateway offset | \(offsetText(trial)) |")
        out.append("| Observed | \(seconds(a.observedTime)) s |")
        out.append("| Online | \(seconds(a.totalOnlineTime)) s (\(percent(a.totalOnlineTime, of: a.observedTime))) |")
        out.append("| Outages | \(a.outageCount): \(a.recoveredCount) recovered, \(a.censoredCount) censored |")
        out.append("| Reliability | \(reliabilityText(trial)) |")
        out.append("")
        out.append("## Lines")
        out.append("")
        out.append("| Trace | Lines | Refused | Malformed | Out of order |")
        out.append("|---|---|---|---|---|")
        out.append(linesRow("Mac (client)", trial.client))
        if let gateway = trial.gateway {
            out.append(linesRow("iPhone (gateway)", gateway))
        } else {
            out.append("| iPhone (gateway) | not supplied | | | |")
        }
        if trial.client.rejected + (trial.gateway?.rejected ?? 0) > 0 {
            out.append("")
            var parts: [String] = []
            if trial.client.rejected > 0 { parts.append("Mac: " + rejectionText(trial.clientRejections)) }
            if (trial.gateway?.rejected ?? 0) > 0 { parts.append("iPhone: " + rejectionText(trial.gatewayRejections)) }
            out.append("Refused lines by reason. \(parts.joined(separator: ". ")). A refused line matched an address, host name, UUID, MAC address or long hex pattern, or held text the recorder never writes. Check how the export was made before keeping it anywhere, and never commit it.")
        }
        out.append("")
        out.append("## Reconnect and first data")
        out.append("")
        out.append("| Measure | Samples | Result |")
        out.append("|---|---|---|")
        out.append("| Reconnect, recovered outages | \(a.reconnect.count) | \(statistic(a.reconnect, threshold: threshold)) |")
        out.append("| Time to first data after reconnect | \(a.firstData.count) | \(statistic(a.firstData, threshold: threshold)) |")
        out.append("")
        out.append("## Outages")
        out.append("")
        if a.outages.isEmpty {
            out.append("None in the observed time.")
        } else {
            out.append("| # | Start (s) | End (s) | Duration (s) | End | First failing layer | First failure event | Phone lifecycle at start | First data after (s) |")
            out.append("|---|---|---|---|---|---|---|---|---|")
            for (index, outage) in a.outages.enumerated() {
                var event = "none in window"
                if let e = outage.firstFailureEvent {
                    event = "\(sideName(e.side)) \(code(e.entry.kind)) \(code(e.entry.value)) at \(seconds(e.time)) s"
                }
                let phase = outage.gatewayLifecycleAtStart.map(code) ?? "none recorded"
                let data = outage.timeToFirstData.map(seconds) ?? "none"
                out.append("| \(index + 1) | \(seconds(outage.start)) | \(seconds(outage.end)) | \(seconds(outage.duration)) | \(outage.endReason.rawValue) | \(outage.firstFailure.rawValue) | \(event) | \(phase) | \(data) |")
            }
        }
        out.append("")
        out.append(contentsOf: flowMarkdown(trial))
        out.append("## Method")
        out.append("")
        out.append("- Timeline: the Mac trace; iPhone times plus the gateway offset.")
        let end = trial.options.observationEnd.map { "\(seconds($0)) s, supplied" } ?? "the last Mac entry"
        out.append("- Observation end: \(end).")
        let kinds = trial.options.firstDataKinds.filter(isSafeKind).sorted().map { "`\($0)`" }.joined(separator: ", ")
        out.append("- Failure lookback: \(seconds(trial.options.failureLookback)) s. First data kinds: \(kinds.isEmpty ? "none" : kinds); a `resume` counts only with streams above zero.")
        out.append("- Statistics: \(TraceAnalysis.DurationSummary.methodDescription). D14: percentiles only at \(threshold) or more samples; below that, ranges.")
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: - BLE flow and paths (T1.4)

    /// Rows shown per side in the run and path tables; the rest are counted.
    static let flowRowLimit = 50

    static func mebibytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }

    /// `part` per MiB of `bytes`, one decimal; "n/a" with no bytes.
    static func perMiB(_ part: UInt64, of bytes: UInt64) -> String {
        bytes > 0 ? fixed(Double(part) / mebibytes(bytes), decimals: 1) : "n/a"
    }

    static func flowModes(_ side: TraceAnalysis.BLEFlowSide) -> String {
        let modes = side.creditModes.filter { TraceAnalysis.creditModeNames.contains($0) }
        return modes.isEmpty ? "none recorded" : modes.map { "`\($0)`" }.joined(separator: " then ")
    }

    static func flowMarkdown(_ trial: Trial) -> [String] {
        let sides: [TraceAnalysis.BLEFlowSide] = [trial.clientFlow] + (trial.gatewayFlow.map { [$0] } ?? [])
        var out: [String] = ["## BLE flow and data-link paths", ""]
        if sides.allSatisfy({ $0.isEmpty }) {
            out.append("No `bleFlow`, `bleGrants`, `creditMode`, `pathAccepted` or `path` entries in \(trial.gatewayFlow == nil ? "the Mac trace" : "either trace").")
            out.append("")
            return out
        }
        let gatewayAligned = trial.offset != nil
        out.append("Counters are cumulative per BLE link and counted from zero again after a reset. Bytes are BLE flow payload (sealed data-link records), not application bytes. Sustained rates use each run's interior intervals only. \(trial.gatewayFlow == nil ? "" : (gatewayAligned ? "iPhone times are on the Mac timeline." : "iPhone times are on the iPhone's own clock (no offset)."))".trimmingCharacters(in: .whitespaces))
        out.append("")
        func cells(_ value: (TraceAnalysis.BLEFlowSide) -> String) -> String {
            let mac = value(trial.clientFlow)
            let phone = trial.gatewayFlow.map(value) ?? "not supplied"
            return "| \(mac) | \(phone) |"
        }
        out.append("| Item | Mac | iPhone |")
        out.append("|---|---|---|")
        out.append("| Credit mode " + cells(flowModes))
        out.append("| Flow samples " + cells({ String($0.samples) }))
        out.append("| Data sent (B) " + cells({ String($0.bytesSent) }))
        out.append("| Data received (B) " + cells({ String($0.bytesReceived) }))
        out.append("| Grants sent / received " + cells({ "\($0.grantsSent) / \($0.grantsReceived)" }))
        out.append("| Control bytes sent / received " + cells({ "\($0.controlBytesSent) / \($0.controlBytesReceived)" }))
        out.append("| Grants sent per MiB received " + cells({ perMiB($0.grantsSent, of: $0.bytesReceived) }))
        out.append("| Grants received per MiB sent " + cells({ perMiB($0.grantsReceived, of: $0.bytesSent) }))
        out.append("| Control bytes sent, % of data received " + cells({ percent(Double($0.controlBytesSent), of: Double($0.bytesReceived)) }))
        out.append("| Credit stalls " + cells({ String($0.creditStalls) }))
        out.append("| Peak queued (B) " + cells({ String($0.peakQueuedBytes) }))
        out.append("| Peak oldest queued age (s) " + cells({ seconds($0.peakOldestQueuedAge) }))
        out.append("| Counter resets " + cells({ String($0.counterResets) }))
        out.append("| Unusable flow entries " + cells({ String($0.unusableEntries) }))
        out.append("")

        out.append("### Runs")
        out.append("")
        if sides.allSatisfy({ $0.runs.isEmpty }) {
            out.append("No run: no data moved between two flow samples.")
        } else {
            out.append("| Side | # | Start (s) | End (s) | Sent (B) | Received (B) | Sustained send (B/s) | Sustained receive (B/s) | Interior intervals | Grants sent / received | Control bytes sent / received | Stalls | Peak queue age (s) |")
            out.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
            for side in sides {
                for (index, run) in side.runs.prefix(flowRowLimit).enumerated() {
                    let send = run.sustainedSendRate.map { fixed($0, decimals: 0) } ?? "n/a"
                    let receive = run.sustainedReceiveRate.map { fixed($0, decimals: 0) } ?? "n/a"
                    var grants = "n/a"
                    if let s = run.grantsSent, let r = run.grantsReceived { grants = "\(s) / \(r)" }
                    var control = "n/a"
                    if let s = run.controlBytesSent, let r = run.controlBytesReceived { control = "\(s) / \(r)" }
                    out.append("| \(sideName(side.side)) | \(index + 1) | \(seconds(run.start)) | \(seconds(run.end)) | \(run.bytesSent) | \(run.bytesReceived) | \(send) | \(receive) | \(run.interiorIntervals) | \(grants) | \(control) | \(run.creditStalls) | \(seconds(run.peakOldestQueuedAge)) |")
                }
                if side.runs.count > flowRowLimit {
                    out.append("| \(sideName(side.side)) | \(side.runs.count - flowRowLimit) more runs not shown; see `--format flowcsv` | | | | | | | | | | | |")
                }
            }
        }
        out.append("")

        out.append("### Data-link paths")
        out.append("")
        if sides.allSatisfy({ $0.paths.isEmpty }) {
            out.append("No `pathAccepted` or `path` entries.")
        } else {
            out.append("| Side | Time (s) | Check | Path for transport |")
            out.append("|---|---|---|---|")
            for side in sides {
                for item in side.paths.prefix(flowRowLimit) {
                    let check = item.entry.kind == "pathAccepted" ? "accepted" : "refused"
                    out.append("| \(sideName(side.side)) | \(seconds(item.time)) | \(check) | \(code(item.entry.value)) |")
                }
                if side.paths.count > flowRowLimit {
                    out.append("| \(sideName(side.side)) | \(side.paths.count - flowRowLimit) more not shown | | |")
                }
            }
        }
        out.append("")
        return out
    }

    /// T1.4: one `side` row per trace and one `run` row per run, for spreadsheets. Not read
    /// by `summarize`; the trial CSV (`csv(_:)`) is unchanged.
    public static let flowCSVHeader: [String] = [
        "record", "variant", "lifecycle", "side", "index", "start_s", "end_s",
        "bytes_sent", "bytes_received", "intervals", "interior_intervals",
        "sustained_send_bytes_per_s", "sustained_receive_bytes_per_s",
        "grants_sent", "grants_received", "control_bytes_sent", "control_bytes_received",
        "credit_stalls", "peak_queued_bytes", "peak_oldest_queued_age_s", "credit_modes", "counter_resets",
    ]

    public static func flowCSV(_ trial: Trial) -> String {
        let variant = variantLabel(trial.variant)
        let lifecycle = lifecycleLabel(trial.lifecycle)
        let sides: [TraceAnalysis.BLEFlowSide] = [trial.clientFlow] + (trial.gatewayFlow.map { [$0] } ?? [])
        var rows: [[String]] = [flowCSVHeader]
        func text(_ value: UInt64?) -> String { value.map { String($0) } ?? "" }
        func rate(_ value: Double?) -> String { value.map { fixed($0, decimals: 0) } ?? "" }
        for side in sides {
            let modes: String = side.creditModes.filter { TraceAnalysis.creditModeNames.contains($0) }.joined(separator: "+")
            var row: [String] = ["side", variant, lifecycle, side.side.rawValue, "", "", ""]
            row += [String(side.bytesSent), String(side.bytesReceived), "", "", "", ""]
            row += [String(side.grantsSent), String(side.grantsReceived)]
            row += [String(side.controlBytesSent), String(side.controlBytesReceived)]
            row += [String(side.creditStalls), String(side.peakQueuedBytes), seconds(side.peakOldestQueuedAge)]
            row += [modes, String(side.counterResets)]
            rows.append(row)
            for (index, run) in side.runs.enumerated() {
                var runRow: [String] = ["run", variant, lifecycle, side.side.rawValue, String(index + 1)]
                runRow += [seconds(run.start), seconds(run.end), String(run.bytesSent), String(run.bytesReceived)]
                runRow += [String(run.intervals), String(run.interiorIntervals)]
                runRow += [rate(run.sustainedSendRate), rate(run.sustainedReceiveRate)]
                runRow += [text(run.grantsSent), text(run.grantsReceived)]
                runRow += [text(run.controlBytesSent), text(run.controlBytesReceived)]
                runRow += [String(run.creditStalls), String(run.peakQueuedBytes), seconds(run.peakOldestQueuedAge)]
                runRow += ["", ""]
                rows.append(runRow)
            }
        }
        return rows.map { $0.map(csvEscape).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    static func offsetText(_ trial: Trial) -> String {
        switch trial.offsetSource {
        case .supplied:
            return "\(seconds(trial.offset ?? 0)) s, supplied"
        case .estimated(let kind):
            return "\(seconds(trial.offset ?? 0)) s, estimated from the first `dataLinkReady` `\(kind.rawValue)` on both ends; uncertainty about one link round trip, not measured"
        case .unaligned:
            return "none: no shared `dataLinkReady` event, so the Mac trace was analyzed alone; phone lifecycle and phone-side failures are not used"
        case .noGateway:
            return "none: no iPhone trace"
        }
    }

    static func reliabilityText(_ trial: Trial) -> String {
        var sides: [String] = []
        if trial.client.isUnreliable { sides.append("Mac") }
        if trial.gateway?.isUnreliable ?? false { sides.append("iPhone") }
        if sides.isEmpty { return "at most 1 % of lines malformed or refused on each side" }
        return "unreliable: more than 1 % of lines malformed or refused in the \(sides.joined(separator: " and ")) trace"
    }

    static func linesRow(_ name: String, _ counts: LineCounts) -> String {
        "| \(name) | \(counts.lines) | \(counts.rejected) | \(counts.malformed) | \(counts.outOfOrder) |"
    }

    static func rejectionText(_ rejections: [RejectionReason: Int]) -> String {
        RejectionReason.allCases.compactMap { reason -> String? in
            guard let n = rejections[reason], n > 0 else { return nil }
            return "\(reason.rawValue) \(n)"
        }.joined(separator: ", ")
    }

    // MARK: - CSV for one trial

    /// One header for both row types. A `trial` row fills the first 18 columns, an
    /// `outage` row the first three and the last 12. Empty means not applicable.
    public static let csvHeader: [String] = [
        "record", "variant", "lifecycle",
        "offset_s", "offset_source", "observed_s", "online_s", "outages", "recovered", "censored",
        "client_lines", "client_rejected", "client_malformed", "client_out_of_order",
        "gateway_lines", "gateway_rejected", "gateway_malformed", "gateway_out_of_order",
        "index", "start_s", "end_s", "duration_s", "end_reason", "first_failure",
        "first_failure_side", "first_failure_kind", "first_failure_value", "first_failure_at_s",
        "phone_lifecycle_at_start", "time_to_first_data_s",
    ]

    static let trialColumns = 18
    static let outageColumns = 12

    public static func csv(_ trial: Trial) -> String {
        let a = trial.analysis
        let variant = variantLabel(trial.variant)
        let lifecycle = lifecycleLabel(trial.lifecycle)
        var rows: [[String]] = [csvHeader]
        var trialRow = ["trial", variant, lifecycle,
                        trial.offset.map(seconds) ?? "", trial.offsetSource.token,
                        seconds(a.observedTime), seconds(a.totalOnlineTime),
                        String(a.outageCount), String(a.recoveredCount), String(a.censoredCount),
                        String(trial.client.lines), String(trial.client.rejected),
                        String(trial.client.malformed), String(trial.client.outOfOrder)]
        if let g = trial.gateway {
            trialRow += [String(g.lines), String(g.rejected), String(g.malformed), String(g.outOfOrder)]
        } else {
            trialRow += ["", "", "", ""]
        }
        rows.append(trialRow + Array(repeating: "", count: outageColumns))
        for (index, outage) in a.outages.enumerated() {
            let e = outage.firstFailureEvent
            let kind = e.map { $0.entry.kind }.flatMap { isSafeKind($0) ? $0 : nil } ?? ""
            let value = e.map { $0.entry.value }.flatMap { isSafeValue($0) ? $0 : nil } ?? ""
            let phase = outage.gatewayLifecycleAtStart.flatMap { isSafeValue($0) ? $0 : nil } ?? ""
            let fields = [String(index + 1), seconds(outage.start), seconds(outage.end), seconds(outage.duration),
                          outage.endReason.rawValue, outage.firstFailure.rawValue,
                          e.map { $0.side.rawValue } ?? "", kind, value, e.map { seconds($0.time) } ?? "",
                          phase, outage.timeToFirstData.map(seconds) ?? ""]
            rows.append(["outage", variant, lifecycle] + Array(repeating: "", count: trialColumns - 3) + fields)
        }
        return rows.map { $0.map(csvEscape).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    static func csvEscape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// RFC 4180 fields of one line, or nil if its quoting is broken.
    static func csvFields(_ line: String) -> [String]? {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var afterClosingQuote = false
        var fieldStarted = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        current.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                    afterClosingQuote = true
                } else {
                    current.append(c)
                }
                i += 1
                continue
            }
            if c == "," {
                fields.append(current)
                current = ""
                afterClosingQuote = false
                fieldStarted = false
            } else if afterClosingQuote {
                return nil
            } else if c == "\"" {
                guard !fieldStarted else { return nil }
                inQuotes = true
                fieldStarted = true
            } else {
                current.append(c)
                fieldStarted = true
            }
            i += 1
        }
        guard !inQuotes else { return nil }
        fields.append(current)
        return fields
    }

    // MARK: - Reading CSVs back

    public struct OutageRecord: Equatable, Sendable {
        public let duration: Double
        public let endReason: TraceAnalysis.OutageEnd
        public let firstFailure: TraceAnalysis.FailureLayer
        public let timeToFirstData: Double?

        public init(duration: Double, endReason: TraceAnalysis.OutageEnd,
                    firstFailure: TraceAnalysis.FailureLayer, timeToFirstData: Double?) {
            self.duration = duration
            self.endReason = endReason
            self.firstFailure = firstFailure
            self.timeToFirstData = timeToFirstData
        }
    }

    /// One trial as read back from its CSV: what pooling needs, at millisecond resolution.
    public struct TrialRecord: Equatable, Sendable {
        public let variant: RecoveryExperiment.Strategy?
        public let lifecycle: RecoveryExperiment.Lifecycle?
        public let offsetSource: OffsetSource
        public let observed: Double
        public let online: Double
        public let client: LineCounts
        public let gateway: LineCounts?
        public let outages: [OutageRecord]

        public init(variant: RecoveryExperiment.Strategy?, lifecycle: RecoveryExperiment.Lifecycle?,
                    offsetSource: OffsetSource, observed: Double, online: Double,
                    client: LineCounts, gateway: LineCounts?, outages: [OutageRecord]) {
            self.variant = variant
            self.lifecycle = lifecycle
            self.offsetSource = offsetSource
            self.observed = observed
            self.online = online
            self.client = client
            self.gateway = gateway
            self.outages = outages
        }

        public var isUnreliable: Bool { client.isUnreliable || (gateway?.isUnreliable ?? false) }
    }

    /// The record `parseCSV(csv(trial))` returns, built directly.
    public static func record(of trial: Trial) -> TrialRecord {
        func ms(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
        let a = trial.analysis
        return TrialRecord(variant: trial.variant, lifecycle: trial.lifecycle, offsetSource: trial.offsetSource,
                           observed: ms(a.observedTime), online: ms(a.totalOnlineTime),
                           client: trial.client, gateway: trial.gateway,
                           outages: a.outages.map {
                               OutageRecord(duration: ms($0.duration), endReason: $0.endReason,
                                            firstFailure: $0.firstFailure, timeToFirstData: $0.timeToFirstData.map(ms))
                           })
    }

    /// A problem in a CSV file. `problem` is fixed text from this tool, never file content.
    public struct CSVError: Error, Equatable, Sendable {
        public let line: Int
        public let problem: String

        public init(line: Int, problem: String) {
            self.line = line
            self.problem = problem
        }
    }

    /// Reads a CSV written by `csv(_:)`. Strict: any unexpected header, field, count or
    /// sensitive-looking text is an error naming the line, not the content.
    public static func parseCSV(_ text: String) throws -> TrialRecord {
        let screener = Screener()
        var header = false
        var trial: (variant: RecoveryExperiment.Strategy?, lifecycle: RecoveryExperiment.Lifecycle?,
                    source: OffsetSource, observed: Double, online: Double,
                    outages: Int, recovered: Int, censored: Int,
                    client: LineCounts, gateway: LineCounts?)?
        var outages: [OutageRecord] = []
        var lineNumber = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            lineNumber += 1
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if let reason = screener.reason(forText: line) {
                throw CSVError(line: lineNumber, problem: "refused: matches the \(reason.rawValue) pattern")
            }
            guard let fields = csvFields(line) else { throw CSVError(line: lineNumber, problem: "broken quoting") }
            if !header {
                guard fields == csvHeader else {
                    throw CSVError(line: lineNumber, problem: "not a topspot-trace CSV header")
                }
                header = true
                continue
            }
            guard fields.count == csvHeader.count else {
                throw CSVError(line: lineNumber, problem: "expected \(csvHeader.count) fields")
            }
            let reader = FieldReader(fields: fields, line: lineNumber)
            let variant = try reader.variant(1)
            let lifecycle = try reader.lifecycle(2)
            switch fields[0] {
            case "trial":
                guard trial == nil else { throw CSVError(line: lineNumber, problem: "more than one trial row") }
                try reader.requireEmpty(trialColumns..<csvHeader.count)
                let source = try reader.offsetSource(4)
                let offset = try reader.optionalDecimal(3)
                guard (offset == nil) == (source == .unaligned || source == .noGateway) else {
                    throw CSVError(line: lineNumber, problem: "offset does not match its source")
                }
                let client = LineCounts(lines: try reader.count(10), rejected: try reader.count(11),
                                        malformed: try reader.count(12), outOfOrder: try reader.count(13))
                var gateway: LineCounts?
                if fields[14...17].allSatisfy({ $0.isEmpty }) {
                    guard source == .noGateway else { throw CSVError(line: lineNumber, problem: "gateway counts missing") }
                } else {
                    gateway = LineCounts(lines: try reader.count(14), rejected: try reader.count(15),
                                         malformed: try reader.count(16), outOfOrder: try reader.count(17))
                }
                let observed = try reader.decimal(5)
                let online = try reader.decimal(6)
                guard observed >= 0, online >= 0, online <= observed + 0.0015 else {
                    throw CSVError(line: lineNumber, problem: "online or observed time out of range")
                }
                let outageCount = try reader.count(7)
                let recoveredCount = try reader.count(8)
                let censoredCount = try reader.count(9)
                trial = (variant: variant, lifecycle: lifecycle, source: source, observed: observed, online: online,
                         outages: outageCount, recovered: recoveredCount, censored: censoredCount,
                         client: client, gateway: gateway)
            case "outage":
                guard let t = trial else { throw CSVError(line: lineNumber, problem: "outage row before the trial row") }
                guard variant == t.variant, lifecycle == t.lifecycle else {
                    throw CSVError(line: lineNumber, problem: "labels differ from the trial row")
                }
                try reader.requireEmpty(3..<trialColumns)
                guard try reader.count(18) == outages.count + 1 else {
                    throw CSVError(line: lineNumber, problem: "outage index out of sequence")
                }
                let start = try reader.decimal(19)
                let end = try reader.decimal(20)
                let duration = try reader.decimal(21)
                guard duration >= 0, abs(end - start - duration) <= 0.0015 else {
                    throw CSVError(line: lineNumber, problem: "duration does not match start and end")
                }
                guard let endReason = TraceAnalysis.OutageEnd(rawValue: fields[22]) else {
                    throw CSVError(line: lineNumber, problem: "unknown end reason")
                }
                guard let layer = TraceAnalysis.FailureLayer(rawValue: fields[23]) else {
                    throw CSVError(line: lineNumber, problem: "unknown failure layer")
                }
                let hasEvent = !fields[24].isEmpty
                guard fields[24].isEmpty || TraceAnalysis.Side(rawValue: fields[24]) != nil,
                      hasEvent == !fields[25].isEmpty, hasEvent == !fields[27].isEmpty,
                      hasEvent == (layer != .unknown),
                      fields[25].isEmpty || isSafeKind(fields[25]),
                      isSafeValue(fields[26]), isSafeValue(fields[28]) else {
                    throw CSVError(line: lineNumber, problem: "failure event fields are inconsistent or hold unexpected text")
                }
                _ = try reader.optionalDecimal(27)
                let firstData = try reader.optionalDecimal(29)
                guard firstData == nil || endReason == .recovered else {
                    throw CSVError(line: lineNumber, problem: "first data on an outage that did not recover")
                }
                outages.append(OutageRecord(duration: duration, endReason: endReason, firstFailure: layer,
                                            timeToFirstData: firstData))
            default:
                throw CSVError(line: lineNumber, problem: "unknown record type")
            }
        }
        guard header else { throw CSVError(line: max(lineNumber, 1), problem: "empty file") }
        guard let t = trial else { throw CSVError(line: lineNumber, problem: "no trial row") }
        let recovered = outages.filter { $0.endReason == .recovered }.count
        guard t.outages == outages.count, t.recovered == recovered, t.censored == outages.count - recovered else {
            throw CSVError(line: lineNumber, problem: "outage counts do not match the outage rows")
        }
        return TrialRecord(variant: t.variant, lifecycle: t.lifecycle, offsetSource: t.source,
                           observed: t.observed, online: t.online, client: t.client, gateway: t.gateway,
                           outages: outages)
    }

    struct FieldReader {
        let fields: [String]
        let line: Int

        func fail(_ problem: String) -> CSVError { CSVError(line: line, problem: problem) }

        func variant(_ i: Int) throws -> RecoveryExperiment.Strategy? {
            if fields[i] == TraceReport.unspecifiedLabel { return nil }
            guard let v = TraceReport.variant(named: fields[i]) else { throw fail("unknown variant") }
            return v
        }

        func lifecycle(_ i: Int) throws -> RecoveryExperiment.Lifecycle? {
            if fields[i] == TraceReport.unspecifiedLabel { return nil }
            guard let l = RecoveryExperiment.Lifecycle(rawValue: fields[i]) else { throw fail("unknown lifecycle") }
            return l
        }

        func offsetSource(_ i: Int) throws -> OffsetSource {
            guard let s = OffsetSource(token: fields[i]) else { throw fail("unknown offset source") }
            return s
        }

        func requireEmpty(_ range: Range<Int>) throws {
            guard fields[range].allSatisfy({ $0.isEmpty }) else { throw fail("field filled that this row type leaves empty") }
        }

        func count(_ i: Int) throws -> Int {
            let s = fields[i]
            guard !s.isEmpty, s.unicodeScalars.count <= 12, s.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let n = Int(s) else { throw fail("expected a whole number in column \(TraceReport.csvHeader[i])") }
            return n
        }

        func decimal(_ i: Int) throws -> Double {
            guard let v = TraceReport.parseDecimal(fields[i]) else {
                throw fail("expected a decimal number in column \(TraceReport.csvHeader[i])")
            }
            return v
        }

        func optionalDecimal(_ i: Int) throws -> Double? {
            fields[i].isEmpty ? nil : try decimal(i)
        }
    }

    /// Plain decimal text only ("-12.345"): no exponents, "nan", "inf" or hex.
    static func parseDecimal(_ text: String) -> Double? {
        var body = Substring(text)
        if body.hasPrefix("-") { body = body.dropFirst() }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), body.count <= 24,
              parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 } }),
              let value = Double(text), value.isFinite else { return nil }
        return value
    }

    // MARK: - Pooling trials of one variant

    public struct PooledSummary: Equatable, Sendable {
        public let variant: RecoveryExperiment.Strategy?
        public let lifecycle: RecoveryExperiment.Lifecycle?
        public let trials: Int
        public let unalignedTrials: Int
        public let unreliableTrials: Int
        public let observed: Double
        public let online: Double
        public let outages: Int
        public let recovered: Int
        public let censored: Int
        public let reconnect: TraceAnalysis.DurationSummary
        public let firstData: TraceAnalysis.DurationSummary
        public let failureLayers: [TraceAnalysis.FailureLayer: Int]
        public let refusedLines: Int
        public let malformedLines: Int

        public init(variant: RecoveryExperiment.Strategy?, lifecycle: RecoveryExperiment.Lifecycle?,
                    trials: Int, unalignedTrials: Int, unreliableTrials: Int, observed: Double, online: Double,
                    outages: Int, recovered: Int, censored: Int,
                    reconnect: TraceAnalysis.DurationSummary, firstData: TraceAnalysis.DurationSummary,
                    failureLayers: [TraceAnalysis.FailureLayer: Int], refusedLines: Int, malformedLines: Int) {
            self.variant = variant
            self.lifecycle = lifecycle
            self.trials = trials
            self.unalignedTrials = unalignedTrials
            self.unreliableTrials = unreliableTrials
            self.observed = observed
            self.online = online
            self.outages = outages
            self.recovered = recovered
            self.censored = censored
            self.reconnect = reconnect
            self.firstData = firstData
            self.failureLayers = failureLayers
            self.refusedLines = refusedLines
            self.malformedLines = malformedLines
        }
    }

    static let layerOrder: [TraceAnalysis.FailureLayer] = [.control, .dataLink, .cellular, .ambiguous, .unknown]

    struct GroupKey: Hashable {
        let variant: RecoveryExperiment.Strategy?
        let lifecycle: RecoveryExperiment.Lifecycle?
    }

    /// Pools trials by lifecycle and variant. Groups come in `Lifecycle.allCases` order,
    /// then `knownVariants` order, with unspecified labels last.
    public static func pool(_ trials: [TrialRecord], minimumSamplesForP95: Int = 20) -> [PooledSummary] {
        var groups: [GroupKey: [TrialRecord]] = [:]
        for trial in trials {
            groups[GroupKey(variant: trial.variant, lifecycle: trial.lifecycle), default: []].append(trial)
        }
        func lifecycleRank(_ l: RecoveryExperiment.Lifecycle?) -> Int {
            l.flatMap { RecoveryExperiment.Lifecycle.allCases.firstIndex(of: $0) } ?? RecoveryExperiment.Lifecycle.allCases.count
        }
        func variantRank(_ v: RecoveryExperiment.Strategy?) -> Int {
            v.flatMap { knownVariants.firstIndex(of: $0) } ?? knownVariants.count
        }
        let keys = groups.keys.sorted {
            (lifecycleRank($0.lifecycle), variantRank($0.variant), variantLabel($0.variant))
                < (lifecycleRank($1.lifecycle), variantRank($1.variant), variantLabel($1.variant))
        }
        return keys.map { key -> PooledSummary in
            let members = groups[key] ?? []
            let outages = members.flatMap { $0.outages }
            let recovered = outages.filter { $0.endReason == .recovered }
            var layers: [TraceAnalysis.FailureLayer: Int] = [:]
            for outage in outages { layers[outage.firstFailure, default: 0] += 1 }
            return PooledSummary(
                variant: key.variant, lifecycle: key.lifecycle, trials: members.count,
                unalignedTrials: members.filter { $0.offsetSource == .unaligned || $0.offsetSource == .noGateway }.count,
                unreliableTrials: members.filter { $0.isUnreliable }.count,
                observed: members.reduce(0) { $0 + $1.observed }, online: members.reduce(0) { $0 + $1.online },
                outages: outages.count, recovered: recovered.count, censored: outages.count - recovered.count,
                reconnect: TraceAnalysis.summarize(recovered.map { $0.duration }, minimumSamplesForP95: minimumSamplesForP95),
                firstData: TraceAnalysis.summarize(outages.compactMap { $0.timeToFirstData }, minimumSamplesForP95: minimumSamplesForP95),
                failureLayers: layers,
                refusedLines: members.reduce(0) { $0 + $1.client.rejected + ($1.gateway?.rejected ?? 0) },
                malformedLines: members.reduce(0) { $0 + $1.client.malformed + ($1.gateway?.malformed ?? 0) })
        }
    }

    public static func summaryMarkdown(_ pooled: [PooledSummary], minimumSamplesForP95: Int = 20) -> String {
        let threshold = minimumSamplesForP95
        let trials = pooled.reduce(0) { $0 + $1.trials }
        var out: [String] = []
        out.append("# Trace summary · \(trials) \(trials == 1 ? "trial" : "trials")")
        out.append("")
        out.append("Pooled by `topspot-trace summarize` from CSV files written by `topspot-trace analyze --format csv`, one file per trial. It holds only times, counts and fixed names.")
        out.append("")
        out.append("| Lifecycle | Variant | Trials | Observed (s) | Online | Outages | Recovered | Censored | Reconnect (s) | First data (s) |")
        out.append("|---|---|---|---|---|---|---|---|---|---|")
        for p in pooled {
            out.append("| `\(lifecycleLabel(p.lifecycle))` | `\(variantLabel(p.variant))` | \(p.trials) | \(seconds(p.observed)) | \(percent(p.online, of: p.observed)) | \(p.outages) | \(p.recovered) | \(p.censored) | n = \(p.reconnect.count); \(statistic(p.reconnect, threshold: threshold)) | n = \(p.firstData.count); \(statistic(p.firstData, threshold: threshold)) |")
        }
        out.append("")
        out.append("## First failing layer")
        out.append("")
        out.append("| Lifecycle | Variant | " + layerOrder.map { $0.rawValue }.joined(separator: " | ") + " |")
        out.append("|---|---|" + layerOrder.map { _ in "---|" }.joined())
        for p in pooled {
            out.append("| `\(lifecycleLabel(p.lifecycle))` | `\(variantLabel(p.variant))` | " + layerOrder.map { String(p.failureLayers[$0] ?? 0) }.joined(separator: " | ") + " |")
        }
        out.append("")
        out.append("## Notes")
        out.append("")
        out.append("- Statistics: \(TraceAnalysis.DurationSummary.methodDescription). D14: percentiles only at \(threshold) or more samples; below that, ranges.")
        for p in pooled {
            guard let variant = p.variant, variant != .control, let lifecycle = p.lifecycle else { continue }
            let label = "`\(lifecycle.rawValue)` · `\(variant.token)`"
            if let control = pooled.first(where: { $0.lifecycle == lifecycle && $0.variant == .control }) {
                if min(p.recovered, control.recovered) < threshold {
                    out.append("- \(label) against `control`: fewer than \(threshold) recovered outages on a side; compare ranges, not percentiles, and say the sample is small.")
                }
            } else {
                out.append("- \(label): no control trial under `\(lifecycle.rawValue)` in these files, so it cannot be compared.")
            }
        }
        let unspecified = pooled.filter { $0.variant == nil || $0.lifecycle == nil }.reduce(0) { $0 + $1.trials }
        if unspecified > 0 {
            out.append("- \(unspecified) \(unspecified == 1 ? "trial has" : "trials have") an unspecified variant or lifecycle and cannot be matched to a control.")
        }
        let unaligned = pooled.reduce(0) { $0 + $1.unalignedTrials }
        if unaligned > 0 {
            out.append("- \(unaligned) \(unaligned == 1 ? "trial was" : "trials were") analyzed without the iPhone trace (none given, or no shared `dataLinkReady`); phone lifecycle and phone-side failures were not used there.")
        }
        let unreliable = pooled.reduce(0) { $0 + $1.unreliableTrials }
        if unreliable > 0 {
            out.append("- \(unreliable) \(unreliable == 1 ? "trial has" : "trials have") more than 1 % of lines malformed or refused; treat \(unreliable == 1 ? "it" : "them") as unreliable.")
        }
        let refused = pooled.reduce(0) { $0 + $1.refusedLines }
        let malformed = pooled.reduce(0) { $0 + $1.malformedLines }
        if refused + malformed > 0 {
            out.append("- Trace lines across these trials: \(refused) refused, \(malformed) malformed.")
        }
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: - Command line

    public struct CommandResult: Equatable, Sendable {
        public let exitCode: Int32
        public let standardOutput: String
        public let standardError: String

        public init(exitCode: Int32, standardOutput: String, standardError: String) {
            self.exitCode = exitCode
            self.standardOutput = standardOutput
            self.standardError = standardError
        }
    }

    /// Exit statuses, following sysexits.h.
    public enum ExitCode {
        public static let success: Int32 = 0
        public static let usage: Int32 = 64
        public static let dataError: Int32 = 65
        public static let noInput: Int32 = 66
    }

    /// An error a file reader throws with a short explanation for standard error.
    public struct InputError: Error, Equatable, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }
    }

    public static var usage: String {
        """
        usage:
          topspot-trace analyze --mac FILE --phone FILE [--offset SECONDS] [--end SECONDS]
                                [--variant NAME] [--lifecycle NAME] [--format markdown|csv|flowcsv]
          topspot-trace summarize FILE...
          topspot-trace help

        analyze    Aligns one trial's Mac and iPhone trace exports (JSON Lines) and prints a
                   Markdown report, or with --format csv the trial and its outages as CSV,
                   or with --format flowcsv each trace's BLE flow totals and runs as CSV.
        summarize  Pools CSV files written by `analyze --format csv`, one file per trial, by
                   lifecycle and variant, and prints a Markdown summary.

          --offset SECONDS  Seconds added to iPhone times. Default: estimated from the first
                            data link both traces record as ready.
          --end SECONDS     End of observation on the Mac timeline. Default: the last Mac entry.
          --variant NAME    \(knownVariants.map { $0.token }.joined(separator: ", "))
          --lifecycle NAME  \(RecoveryExperiment.Lifecycle.allCases.map { $0.rawValue }.joined(separator: ", "))

        Reads only the files named and writes only to standard output; errors go to standard
        error. Lines that look like addresses, host names or identifiers are refused and counted.
        Exit status: 0 done, 64 usage error, 65 unusable data, 66 a file could not be read.

        """
    }

    /// Runs the tool. `arguments` excludes the program name. `readFile` is called only for
    /// paths named on the command line, at most once each.
    public static func run(arguments: [String], readFile: (String) throws -> String) -> CommandResult {
        guard let command = arguments.first else {
            return CommandResult(exitCode: ExitCode.usage, standardOutput: "", standardError: usage)
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "--help", "-h":
            return CommandResult(exitCode: ExitCode.success, standardOutput: usage, standardError: "")
        case "analyze":
            return runAnalyze(rest, readFile: readFile)
        case "summarize":
            return runSummarize(rest, readFile: readFile)
        default:
            return usageError("unknown command \(command)")
        }
    }

    static func usageError(_ message: String) -> CommandResult {
        CommandResult(exitCode: ExitCode.usage, standardOutput: "",
                      standardError: "topspot-trace: \(message)\n\n" + usage)
    }

    static func readError(_ path: String, _ error: Error) -> CommandResult {
        let reason = (error as? InputError)?.message ?? "read failed"
        return CommandResult(exitCode: ExitCode.noInput, standardOutput: "",
                             standardError: "topspot-trace: cannot read \(path): \(reason)\n")
    }

    static func runAnalyze(_ arguments: [String], readFile: (String) throws -> String) -> CommandResult {
        let allowed: Set<String> = ["--mac", "--phone", "--offset", "--end", "--variant", "--lifecycle", "--format"]
        var values: [String: String] = [:]
        var i = 0
        while i < arguments.count {
            var name = arguments[i]
            var value: String?
            if name.hasPrefix("--"), let equals = name.firstIndex(of: "=") {
                value = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            }
            guard allowed.contains(name) else { return usageError("unknown option \(name)") }
            if value == nil {
                guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("--") else {
                    return usageError("\(name) needs a value")
                }
                value = arguments[i + 1]
                i += 2
            } else {
                i += 1
            }
            guard values[name] == nil else { return usageError("\(name) given more than once") }
            guard let v = value, !v.isEmpty else { return usageError("\(name) needs a value") }
            values[name] = v
        }
        guard let macPath = values["--mac"] else { return usageError("--mac FILE is required") }
        guard let phonePath = values["--phone"] else { return usageError("--phone FILE is required") }
        guard macPath != phonePath else { return usageError("--mac and --phone name the same file") }

        var offset: Double?
        if let text = values["--offset"] {
            guard let v = Double(text), v.isFinite else { return usageError("--offset needs a number of seconds") }
            offset = v
        }
        var end: Double?
        if let text = values["--end"] {
            guard let v = Double(text), v.isFinite, v >= 0 else { return usageError("--end needs a number of seconds, 0 or more") }
            end = v
        }
        var variant: RecoveryExperiment.Strategy?
        if let name = values["--variant"] {
            guard let v = TraceReport.variant(named: name) else {
                return usageError("--variant must be one of \(knownVariants.map { $0.token }.joined(separator: ", "))")
            }
            variant = v
        }
        var lifecycle: RecoveryExperiment.Lifecycle?
        if let name = values["--lifecycle"] {
            guard let l = RecoveryExperiment.Lifecycle(rawValue: name) else {
                return usageError("--lifecycle must be one of \(RecoveryExperiment.Lifecycle.allCases.map { $0.rawValue }.joined(separator: ", "))")
            }
            lifecycle = l
        }
        let format = values["--format"] ?? "markdown"
        guard ["markdown", "csv", "flowcsv"].contains(format) else {
            return usageError("--format must be markdown, csv or flowcsv")
        }

        let macText: String
        let phoneText: String
        do { macText = try readFile(macPath) } catch { return readError(macPath, error) }
        do { phoneText = try readFile(phonePath) } catch { return readError(phonePath, error) }

        let trial = analyzeTrial(clientJSONLines: macText, gatewayJSONLines: phoneText, variant: variant,
                                 lifecycle: lifecycle, offset: offset, observationEnd: end)
        guard trial.hasClientEntries else {
            return CommandResult(exitCode: ExitCode.dataError, standardOutput: "",
                                 standardError: "topspot-trace: the Mac trace has no usable entries (\(trial.client.lines) lines: \(trial.client.rejected) refused, \(trial.client.malformed) malformed)\n")
        }
        var warnings: [String] = []
        let refused = trial.client.rejected + (trial.gateway?.rejected ?? 0)
        if refused > 0 {
            warnings.append("topspot-trace: warning: \(refused) trace \(refused == 1 ? "line was" : "lines were") refused as possibly sensitive; see the report\n")
        }
        if trial.offsetSource == .unaligned {
            warnings.append("topspot-trace: warning: no shared dataLinkReady event; the Mac trace was analyzed alone\n")
        }
        let output: String
        switch format {
        case "csv": output = csv(trial)
        case "flowcsv": output = flowCSV(trial)
        default: output = markdown(trial)
        }
        return CommandResult(exitCode: ExitCode.success, standardOutput: output, standardError: warnings.joined())
    }

    static func runSummarize(_ arguments: [String], readFile: (String) throws -> String) -> CommandResult {
        guard !arguments.isEmpty else { return usageError("summarize needs at least one CSV file") }
        if let option = arguments.first(where: { $0.hasPrefix("--") }) {
            return usageError("unknown option \(option)")
        }
        guard Set(arguments).count == arguments.count else { return usageError("a file is named more than once") }
        var records: [TrialRecord] = []
        for path in arguments {
            let text: String
            do { text = try readFile(path) } catch { return readError(path, error) }
            do {
                records.append(try parseCSV(text))
            } catch let error as CSVError {
                return CommandResult(exitCode: ExitCode.dataError, standardOutput: "",
                                     standardError: "topspot-trace: \(path) line \(error.line): \(error.problem)\n")
            } catch {
                return CommandResult(exitCode: ExitCode.dataError, standardOutput: "",
                                     standardError: "topspot-trace: \(path): unreadable CSV\n")
            }
        }
        return CommandResult(exitCode: ExitCode.success, standardOutput: summaryMarkdown(pool(records)), standardError: "")
    }
}
