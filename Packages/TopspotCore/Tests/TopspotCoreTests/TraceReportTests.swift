import Foundation
import XCTest
import TopspotCore

// Fixtures use documentation-only addresses and names (RFC 5737, RFC 3849, RFC 7042,
// RFC 6761), so nothing here points at a real device or network.

private func reportLine(_ t: Double, _ kind: String, _ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try! encoder.encode(TraceEntry(t: t, kind: kind, value: value))
    return String(decoding: data, as: UTF8.self)
}

private func reportLines(_ items: [(Double, String, String)]) -> String {
    items.map { reportLine($0.0, $0.1, $0.2) }.joined(separator: "\n")
}

/// Three outages on the Mac: data link, control, then cellular (censored at the end).
private let macTrace = reportLines([
    (0, "status", "connectingControl"),
    (0.5, "dataLinkReady", "peerWiFi"),
    (1, "status", "online(peerWiFi)"),
    (10, "status", "offline(dataPathFailed(peerWiFi))"),
    (14.5, "status", "online(peerWiFi)"),
    (15, "resume", "2"),
    (30, "status", "controlRecovering(none, attempt 1)"),
    (32, "status", "controlRecovering(none, attempt 2)"),
    (37, "status", "online(peerWiFi)"),
    (40, "status", "offline(noCellular)"),
    (50, "queue", "0 bytes, oldest 0.0 s"),
])

/// The iPhone's view: offset 0.25 s from the shared `dataLinkReady`, locked at 5.25 s on
/// the Mac timeline, its data link failing at 9.75 s and cellular lost at 39.25 s.
private let phoneTrace = reportLines([
    (0, "lifecycle", "launch"),
    (0.25, "dataLinkReady", "peerWiFi"),
    (5, "lifecycle", "locked"),
    (9.5, "dataLinkFailed", "peerWiFi"),
    (39, "cellular", "unavailable"),
])

/// One control trial with a single control-layer outage and no iPhone trace.
private let controlMacTrace = reportLines([
    (0, "status", "connectingControl"),
    (1, "status", "online(peerWiFi)"),
    (20, "status", "offline(controlLost)"),
    (23, "status", "online(peerWiFi)"),
    (60, "queue", "0 bytes, oldest 0.0 s"),
])

private func csvRow(_ fields: [String]) -> String { fields.joined(separator: ",") }

private final class FakeFiles {
    var files: [String: String]
    var reads: [String] = []

    init(_ files: [String: String]) { self.files = files }

    func read(_ path: String) throws -> String {
        reads.append(path)
        guard let text = files[path] else { throw TraceReport.InputError("no such file") }
        return text
    }
}

final class TraceReportTests: XCTestCase {
    private func fixtureTrial() -> TraceReport.Trial {
        TraceReport.analyzeTrial(clientJSONLines: macTrace, gatewayJSONLines: phoneTrace,
                                 variant: TraceReport.variant(named: "hb15"), lifecycle: .lockIdle)
    }

    // MARK: Screening

    func testEverythingTheRecorderWritesIsAccepted() {
        var recorder = TraceRecorder(origin: 0)
        let events: [TraceEvent] = [
            .lifecycle("launch"), .lifecycle("free text is recorded as other"), .lifecycle("listenerFailed"),
            .bluetooth(.poweredOff), .status(.online(.peerWiFi)), .status(.stopped),
            .status(.controlRecovering(dataStillFlowing: nil, attempt: 3)),
            .status(.controlRecovering(dataStillFlowing: .bluetooth, attempt: 1)),
            .status(.offline(.peerRejectedMode("reason text"))),
            .status(.offline(.transportUnavailable(.cableNotAttached))),
            .status(.offline(.dataPathFailed(.usb))), .status(.bluetoothUnavailable(.unauthorized)),
            .status(.establishingData(.usb)), .proposal(.auto, .peerWiFi), .proposal(.bluetoothOnly, .bluetooth),
            .decision(accepted: false), .dataLinkReady(.bluetooth), .dataLinkFailed(.usb),
            .pathObserved(.peerToPeer, for: .peerWiFi), .pathObserved(.personalHotspot, for: .usb),
            .resume(streams: 4), .queue(bytes: 65_536, oldestAge: 1.234), .cellular(false),
            .controlRecovered(after: 12.5), .heartbeat(interval: 15),
            .lifecycle("pairingRevoked"), .lifecycle("probeControlReplay"), .lifecycle("probeDataReplay"),
            .lifecycle("probePlaintextGrant"),
            .pathAccepted(.peerToPeer, for: .peerWiFi), .pathAccepted(.usb, for: .usb),
            .creditMode(.awaitingAuthentication), .creditMode(.sealed), .creditMode(.plaintext),
            .bleFlow(BLEFlowSample()),
            .bleFlow(BLEFlowSample(dataBytesSent: 1_234_567, dataBytesReceived: 89, queuedDataBytes: 81_920,
                                   oldestQueuedAge: 2.345, creditStalls: 17, isCreditStalled: true,
                                   grantsSent: 300, grantsReceived: 2, controlBytesSent: 9_600, controlBytesReceived: 40)),
            // The largest values the recorder can write, and values it caps or cleans.
            .bleFlow(BLEFlowSample(dataBytesSent: .max, dataBytesReceived: .max, queuedDataBytes: .max,
                                   oldestQueuedAge: 1e300, creditStalls: .max, isCreditStalled: true,
                                   grantsSent: .max, grantsReceived: .max, controlBytesSent: .max, controlBytesReceived: .max)),
            .bleFlow(BLEFlowSample(queuedDataBytes: -5, oldestQueuedAge: .nan, creditStalls: -1, grantsSent: .min)),
            .bleFlow(BLEFlowSample(oldestQueuedAge: .infinity)),
        ]
        // `bleFlow` writes two entries (`bleFlow` and `bleGrants`).
        let flowEvents = events.filter { if case .bleFlow = $0 { return true } else { return false } }.count
        for (index, event) in events.enumerated() {
            recorder.record(event, now: Double(index) * 1.5 + 1234.001)
        }
        let screened = TraceReport.screen(jsonLines: recorder.exportJSONLines())
        XCTAssertEqual(screened.lineCount, events.count + flowEvents)
        XCTAssertEqual(screened.rejectedCount, 0)
        XCTAssertEqual(TraceAnalysis.parse(jsonLines: screened.acceptedJSONLines).entries.count, events.count + flowEvents)
    }

    func testSensitiveLookingLinesAreRefusedByReason() {
        let cases: [(String, TraceReport.RejectionReason)] = [
            ("192.0.2.10", .ipAddress),
            ("2001:db8::1", .ipAddress),
            ("fe80::1", .ipAddress),
            ("phone.example", .hostname),
            ("user@example.com", .hostname),
            ("123e4567-e89b-12d3-a456-426614174000", .uuid),
            ("00:00:5e:00:53:01", .macAddress),
            ("00-00-5E-00-53-01", .macAddress),
            ("0123456789abcdef0123", .longHexIdentifier),
            ("a|b", .unexpectedText),
            ("tab\there", .unexpectedText),
            (String(repeating: "x", count: 97), .unexpectedText),
        ]
        for (value, reason) in cases {
            XCTAssertEqual(TraceReport.rejectionReason(forLine: reportLine(2, "lifecycle", value)), reason, value)
        }
        // JSON escapes cannot hide an address from the decoded check.
        XCTAssertEqual(TraceReport.rejectionReason(forLine: #"{"kind":"lifecycle","t":2,"value":"\u0031\u0039\u0032.0.2.1"}"#), .ipAddress)
        XCTAssertEqual(TraceReport.rejectionReason(forLine: reportLine(2, "bad kind", "x")), .unexpectedText)
        XCTAssertNil(TraceReport.rejectionReason(forLine: reportLine(2, "status", "controlRecovering(none, attempt 1)")))
        // Not an entry at all: left for TraceAnalysis to count as malformed.
        XCTAssertNil(TraceReport.rejectionReason(forLine: "not json"))
    }

    func testRefusedLinesAreCountedAndNeverShown() {
        let refused = [
            reportLine(1, "lifecycle", "192.0.2.10"),
            #"{"kind":"lifecycle","t":2,"value":"\u0031\u0039\u0032.0.2.1"}"#,
            reportLine(3, "lifecycle", "phone.example"),
            reportLine(4, "lifecycle", "123e4567-e89b-12d3-a456-426614174000"),
            reportLine(6, "lifecycle", "00:00:5e:00:53:01"),
            reportLine(7, "lifecycle", "0123456789abcdef0123"),
            reportLine(8, "lifecycle", "fe80::1"),
            reportLine(11, "lifecycle", "a|b"),
            reportLine(12, "bad kind", "x"),
            reportLine(13, "lifecycle", "user@example.com"),
        ]
        let phone = phoneTrace + "\n" + refused.joined(separator: "\n") + "\nnot json\n"
        let trial = TraceReport.analyzeTrial(clientJSONLines: macTrace, gatewayJSONLines: phone,
                                             variant: .control, lifecycle: .lockIdle)
        XCTAssertEqual(trial.gateway, TraceReport.LineCounts(lines: 16, rejected: 10, malformed: 1, outOfOrder: 0))
        XCTAssertEqual(trial.gatewayRejections, [.ipAddress: 3, .hostname: 2, .uuid: 1, .macAddress: 1,
                                                 .longHexIdentifier: 1, .unexpectedText: 2])
        XCTAssertTrue(trial.isUnreliable)
        // The refused lines change nothing in the analysis.
        XCTAssertEqual(trial.analysis.outages, fixtureTrial().analysis.outages)

        let markdown = TraceReport.markdown(trial)
        let csv = TraceReport.csv(trial)
        for secret in ["192.0.2", "example", "123e4567", "00:00:5e", "0123456789abcdef", "fe80"] {
            XCTAssertFalse(markdown.contains(secret), secret)
            XCTAssertFalse(csv.contains(secret), secret)
        }
        XCTAssertTrue(markdown.contains("iPhone: ipAddress 3, hostname 2, uuid 1, macAddress 1, longHexIdentifier 1, unexpectedText 2."))
        XCTAssertTrue(markdown.contains("| iPhone (gateway) | 16 | 10 | 1 | 0 |"))
        XCTAssertTrue(markdown.contains("| Reliability | unreliable: more than 1 % of lines malformed or refused in the iPhone trace |"))
    }

    // MARK: One trial

    func testMarkdownReportIsFixedAndDeterministic() {
        let trial = fixtureTrial()
        XCTAssertEqual(trial.offsetSource, .estimated(.peerWiFi))
        XCTAssertEqual(trial.offset ?? -1, 0.25, accuracy: 1e-9)
        let markdown = TraceReport.markdown(trial)
        XCTAssertEqual(markdown, TraceReport.markdown(fixtureTrial()))
        let expected = [
            "# Trace report · lockIdle · hb15",
            "| Variant | `hb15` |",
            "| Lifecycle | `lockIdle` |",
            "| Gateway offset | 0.250 s, estimated from the first `dataLinkReady` `peerWiFi` on both ends; uncertainty about one link round trip, not measured |",
            "| Observed | 50.000 s |",
            "| Online | 27.500 s (55.0 %) |",
            "| Outages | 3: 2 recovered, 1 censored |",
            "| Reliability | at most 1 % of lines malformed or refused on each side |",
            "| Mac (client) | 11 | 0 | 0 | 0 |",
            "| iPhone (gateway) | 5 | 0 | 0 | 0 |",
            "| Reconnect, recovered outages | 2 | 4.500 to 7.000 s; below 20 samples, range only |",
            "| Time to first data after reconnect | 1 | 0.500 to 0.500 s; below 20 samples, range only |",
            "| 1 | 10.000 | 14.500 | 4.500 | recovered | dataLink | iPhone `dataLinkFailed` `peerWiFi` at 9.750 s | `locked` | 0.500 |",
            "| 2 | 30.000 | 37.000 | 7.000 | recovered | control | Mac `status` `controlRecovering(none, attempt 1)` at 30.000 s | `locked` | none |",
            "| 3 | 40.000 | 50.000 | 10.000 | observationEnded | cellular | iPhone `cellular` `unavailable` at 39.250 s | `locked` | none |",
            "- Observation end: the last Mac entry.",
            "- Failure lookback: 10.000 s. First data kinds: `resume`; a `resume` counts only with streams above zero.",
        ]
        let lines = Set(markdown.split(separator: "\n").map(String.init))
        for line in expected {
            XCTAssertTrue(lines.contains(line), line)
        }
        XCTAssertFalse(markdown.contains("Refused lines by reason"))
        XCTAssertTrue(markdown.hasSuffix("\n"))
    }

    func testCSVIsFixedAndReadsBack() {
        let trial = fixtureTrial()
        let csv = TraceReport.csv(trial)
        let empty12 = Array(repeating: "", count: 12)
        let empty15 = Array(repeating: "", count: 15)
        let expected = [
            csvRow(TraceReport.csvHeader),
            csvRow(["trial", "hb15", "lockIdle", "0.250", "estimated(peerWiFi)", "50.000", "27.500", "3", "2", "1",
                    "11", "0", "0", "0", "5", "0", "0", "0"] + empty12),
            csvRow(["outage", "hb15", "lockIdle"] + empty15 + ["1", "10.000", "14.500", "4.500", "recovered", "dataLink",
                                                              "gateway", "dataLinkFailed", "peerWiFi", "9.750", "locked", "0.500"]),
            csvRow(["outage", "hb15", "lockIdle"] + empty15 + ["2", "30.000", "37.000", "7.000", "recovered", "control",
                                                              "client", "status", "\"controlRecovering(none, attempt 1)\"",
                                                              "30.000", "locked", ""]),
            csvRow(["outage", "hb15", "lockIdle"] + empty15 + ["3", "40.000", "50.000", "10.000", "observationEnded",
                                                              "cellular", "gateway", "cellular", "unavailable", "39.250",
                                                              "locked", ""]),
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(csv, expected)
        XCTAssertEqual(try TraceReport.parseCSV(csv), TraceReport.record(of: trial))
    }

    func testSuppliedOffsetAndUnalignedTraces() {
        let supplied = TraceReport.analyzeTrial(clientJSONLines: macTrace, gatewayJSONLines: phoneTrace, offset: 0.25)
        XCTAssertEqual(supplied.offsetSource, .supplied)
        XCTAssertEqual(supplied.analysis.outages, fixtureTrial().analysis.outages)
        XCTAssertTrue(TraceReport.markdown(supplied).contains("| Gateway offset | 0.250 s, supplied |"))
        XCTAssertTrue(TraceReport.markdown(supplied).contains("# Trace report · unspecified · unspecified"))

        // No shared data link event: the Mac trace is analyzed alone (procedure, Align step 3).
        let phoneWithoutLink = reportLines([(0, "lifecycle", "launch"), (5, "lifecycle", "locked")])
        let unaligned = TraceReport.analyzeTrial(clientJSONLines: macTrace, gatewayJSONLines: phoneWithoutLink)
        XCTAssertEqual(unaligned.offsetSource, .unaligned)
        XCTAssertNil(unaligned.offset)
        XCTAssertEqual(unaligned.analysis.outages.map(\.firstFailure), [.dataLink, .control, .cellular])
        XCTAssertEqual(unaligned.analysis.outages.map(\.gatewayLifecycleAtStart), [nil, nil, nil])
        XCTAssertEqual(unaligned.gateway?.lines, 2)
        let markdown = TraceReport.markdown(unaligned)
        XCTAssertTrue(markdown.contains("| Gateway offset | none: no shared `dataLinkReady` event"))
        XCTAssertTrue(markdown.contains("| none recorded |"))
        XCTAssertEqual(try TraceReport.parseCSV(TraceReport.csv(unaligned)), TraceReport.record(of: unaligned))
    }

    func testFixedPointFormatting() {
        XCTAssertEqual(TraceReport.fixed(0), "0.000")
        XCTAssertEqual(TraceReport.fixed(4.5), "4.500")
        XCTAssertEqual(TraceReport.fixed(-0.25), "-0.250")
        XCTAssertEqual(TraceReport.fixed(-0.0001), "0.000")
        XCTAssertEqual(TraceReport.fixed(1234.5678), "1234.568")
        XCTAssertEqual(TraceReport.fixed(93.3333, decimals: 1), "93.3")
        XCTAssertEqual(TraceReport.fixed(.nan), "n/a")
        XCTAssertEqual(TraceReport.fixed(.infinity), "n/a")
    }

    // MARK: Reading CSVs back

    func testCSVParsingIsStrict() {
        let good = TraceReport.csv(fixtureTrial())
        let lines = good.split(separator: "\n").map(String.init)
        let cases: [(String, Int, String)] = [
            (good.replacingOccurrences(of: "record,", with: "kind,"), 1, "not a topspot-trace CSV header"),
            (good.replacingOccurrences(of: "hb15", with: "hb15+listener"), 2, "unknown variant"),
            (good.replacingOccurrences(of: "lockIdle", with: "pocket"), 2, "unknown lifecycle"),
            (good.replacingOccurrences(of: "27.500", with: "nan"), 2, "expected a decimal number in column online_s"),
            (good.replacingOccurrences(of: ",locked,", with: ",192.0.2.7,"), 3, "refused: matches the ipAddress pattern"),
            (good.replacingOccurrences(of: "\"controlRecovering(none, attempt 1)\"", with: "\"controlRecovering(none, attempt 1)"),
             4, "broken quoting"),
            (lines.dropLast().joined(separator: "\n"), 4, "outage counts do not match the outage rows"),
            ([lines[0], lines[2]].joined(separator: "\n"), 2, "outage row before the trial row"),
            (lines[0], 1, "no trial row"),
            ("", 1, "empty file"),
        ]
        for (text, line, problem) in cases {
            XCTAssertThrowsError(try TraceReport.parseCSV(text), problem) { error in
                XCTAssertEqual(error as? TraceReport.CSVError, TraceReport.CSVError(line: line, problem: problem))
            }
        }
    }

    // MARK: Pooling

    private func controlTrial() -> TraceReport.Trial {
        TraceReport.analyzeTrial(clientJSONLines: controlMacTrace, gatewayJSONLines: nil,
                                 variant: .control, lifecycle: .lockIdle)
    }

    func testTrialsPoolByLifecycleAndVariant() throws {
        let records = try [fixtureTrial(), controlTrial(), fixtureTrial()].map { try TraceReport.parseCSV(TraceReport.csv($0)) }
        let pooled = TraceReport.pool(records)
        XCTAssertEqual(pooled.map { TraceReport.variantLabel($0.variant) }, ["control", "hb15"])

        let control = pooled[0]
        XCTAssertEqual(control.trials, 1)
        XCTAssertEqual(control.unalignedTrials, 1)
        XCTAssertEqual(control.reconnect.count, 1)
        XCTAssertEqual(control.failureLayers, [.control: 1])

        let variant = pooled[1]
        XCTAssertEqual(variant.trials, 2)
        XCTAssertEqual(variant.outages, 6)
        XCTAssertEqual(variant.recovered, 4)
        XCTAssertEqual(variant.censored, 2)
        XCTAssertEqual(variant.reconnect.count, 4)
        XCTAssertEqual(variant.reconnect.minimum, 4.5)
        XCTAssertEqual(variant.reconnect.maximum, 7)
        XCTAssertNil(variant.reconnect.p95)
        XCTAssertEqual(variant.firstData.count, 2)
        XCTAssertEqual(variant.failureLayers, [.dataLink: 2, .control: 2, .cellular: 2])
        XCTAssertEqual(variant.observed, 100, accuracy: 1e-9)
        XCTAssertEqual(variant.online, 55, accuracy: 1e-9)

        let markdown = TraceReport.summaryMarkdown(pooled)
        let lines = Set(markdown.split(separator: "\n").map(String.init))
        for line in [
            "# Trace summary · 3 trials",
            "| `lockIdle` | `control` | 1 | 60.000 | 93.3 % | 1 | 1 | 0 | n = 1; 3.000 to 3.000 s; below 20 samples, range only | n = 0; no samples |",
            "| `lockIdle` | `hb15` | 2 | 100.000 | 55.0 % | 6 | 4 | 2 | n = 4; 4.500 to 7.000 s; below 20 samples, range only | n = 2; 0.500 to 0.500 s; below 20 samples, range only |",
            "| Lifecycle | Variant | control | dataLink | cellular | ambiguous | unknown |",
            "| `lockIdle` | `control` | 1 | 0 | 0 | 0 | 0 |",
            "| `lockIdle` | `hb15` | 2 | 2 | 2 | 0 | 0 |",
            "- `lockIdle` · `hb15` against `control`: fewer than 20 recovered outages on a side; compare ranges, not percentiles, and say the sample is small.",
        ] {
            XCTAssertTrue(lines.contains(line), line)
        }
        XCTAssertTrue(markdown.contains("- 1 trial was analyzed without the iPhone trace"))
    }

    func testVariantWithoutControlIsFlagged() throws {
        let pooled = TraceReport.pool([try TraceReport.parseCSV(TraceReport.csv(fixtureTrial()))])
        XCTAssertTrue(TraceReport.summaryMarkdown(pooled)
            .contains("- `lockIdle` · `hb15`: no control trial under `lockIdle` in these files, so it cannot be compared."))
    }

    private func syntheticRecord(recoveredOutages n: Int) -> TraceReport.TrialRecord {
        let counts = TraceReport.LineCounts(lines: 100, rejected: 0, malformed: 0, outOfOrder: 0)
        let outages = (1...n).map {
            TraceReport.OutageRecord(duration: Double($0), endReason: .recovered, firstFailure: .dataLink, timeToFirstData: nil)
        }
        return TraceReport.TrialRecord(variant: .control, lifecycle: .lockIdle, offsetSource: .supplied,
                                       observed: 1800, online: 1700, client: counts, gateway: counts, outages: outages)
    }

    func testPercentilesOnlyAtTwentySamples() {
        let twenty = TraceReport.pool([syntheticRecord(recoveredOutages: 20)])
        XCTAssertEqual(twenty[0].reconnect.median, 10.5)
        XCTAssertEqual(twenty[0].reconnect.p95, 19)
        XCTAssertTrue(TraceReport.summaryMarkdown(twenty)
            .contains("n = 20; median 10.500 s, p95 19.000 s, range 1.000 to 20.000 s"))

        let nineteen = TraceReport.pool([syntheticRecord(recoveredOutages: 19)])
        XCTAssertNil(nineteen[0].reconnect.p95)
        let markdown = TraceReport.summaryMarkdown(nineteen)
        XCTAssertTrue(markdown.contains("n = 19; 1.000 to 19.000 s; below 20 samples, range only"))
        XCTAssertFalse(markdown.contains("median 10.000"))
    }

    // MARK: Command line

    func testAnalyzeCommand() {
        let files = FakeFiles(["mac.jsonl": macTrace, "phone.jsonl": phoneTrace])
        let result = TraceReport.run(arguments: ["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl",
                                                 "--variant", "hb15", "--lifecycle", "lockIdle"],
                                     readFile: files.read)
        XCTAssertEqual(result, TraceReport.CommandResult(exitCode: 0, standardOutput: TraceReport.markdown(fixtureTrial()),
                                                         standardError: ""))
        XCTAssertEqual(files.reads, ["mac.jsonl", "phone.jsonl"])

        let csv = TraceReport.run(arguments: ["analyze", "--phone=phone.jsonl", "--mac=mac.jsonl", "--variant=hb15",
                                              "--lifecycle=lockIdle", "--format=csv"],
                                  readFile: files.read)
        XCTAssertEqual(csv.exitCode, 0)
        XCTAssertEqual(csv.standardOutput, TraceReport.csv(fixtureTrial()))

        let supplied = TraceReport.run(arguments: ["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl",
                                                   "--offset", "-1.5", "--end", "45"],
                                       readFile: files.read)
        XCTAssertEqual(supplied.exitCode, 0)
        XCTAssertTrue(supplied.standardOutput.contains("| Gateway offset | -1.500 s, supplied |"))
        XCTAssertTrue(supplied.standardOutput.contains("- Observation end: 45.000 s, supplied."))
    }

    func testAnalyzeCommandErrors() {
        let files = FakeFiles(["mac.jsonl": macTrace, "phone.jsonl": phoneTrace,
                               "bad.jsonl": reportLine(1, "lifecycle", "192.0.2.1") + "\nnot json\n"])
        let usageCases: [([String], String)] = [
            (["analyze", "--mac", "mac.jsonl"], "--phone FILE is required"),
            (["analyze", "--phone", "phone.jsonl"], "--mac FILE is required"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "mac.jsonl"], "--mac and --phone name the same file"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--bogus", "1"], "unknown option --bogus"),
            (["analyze", "--mac", "--phone", "phone.jsonl"], "--mac needs a value"),
            (["analyze", "--mac", "mac.jsonl", "--mac", "phone.jsonl"], "--mac given more than once"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--variant", "hb15+listener"], "--variant must be one of"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--lifecycle", "pocket"], "--lifecycle must be one of"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--offset", "nan"], "--offset needs a number"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--end", "-1"], "--end needs a number"),
            (["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--format", "html"], "--format must be markdown, csv or flowcsv"),
            (["frobnicate"], "unknown command frobnicate"),
        ]
        for (arguments, message) in usageCases {
            let result = TraceReport.run(arguments: arguments, readFile: files.read)
            XCTAssertEqual(result.exitCode, TraceReport.ExitCode.usage, message)
            XCTAssertEqual(result.standardOutput, "", message)
            XCTAssertTrue(result.standardError.contains(message), message)
        }
        XCTAssertEqual(files.reads, [], "usage errors read nothing")

        let missing = TraceReport.run(arguments: ["analyze", "--mac", "mac.jsonl", "--phone", "nope.jsonl"], readFile: files.read)
        XCTAssertEqual(missing.exitCode, TraceReport.ExitCode.noInput)
        XCTAssertEqual(missing.standardError, "topspot-trace: cannot read nope.jsonl: no such file\n")

        let unusable = TraceReport.run(arguments: ["analyze", "--mac", "bad.jsonl", "--phone", "phone.jsonl"], readFile: files.read)
        XCTAssertEqual(unusable.exitCode, TraceReport.ExitCode.dataError)
        XCTAssertEqual(unusable.standardError, "topspot-trace: the Mac trace has no usable entries (2 lines: 1 refused, 1 malformed)\n")
        XCTAssertFalse(unusable.standardError.contains("192.0.2"))

        let refusing = TraceReport.run(arguments: ["analyze", "--mac", "mac.jsonl", "--phone", "bad.jsonl"], readFile: files.read)
        XCTAssertEqual(refusing.exitCode, 0)
        XCTAssertTrue(refusing.standardError.contains("1 trace line was refused"))
        XCTAssertTrue(refusing.standardError.contains("no shared dataLinkReady event"))
        XCTAssertFalse(refusing.standardOutput.contains("192.0.2"))
    }

    func testSummarizeAndHelpCommands() {
        let files = FakeFiles([
            "a.csv": TraceReport.csv(fixtureTrial()),
            "b.csv": TraceReport.csv(controlTrial()),
            "bad.csv": "not,a,header\n",
        ])
        let result = TraceReport.run(arguments: ["summarize", "a.csv", "b.csv"], readFile: files.read)
        let expected = TraceReport.summaryMarkdown(TraceReport.pool([
            TraceReport.record(of: fixtureTrial()), TraceReport.record(of: controlTrial()),
        ]))
        XCTAssertEqual(result, TraceReport.CommandResult(exitCode: 0, standardOutput: expected, standardError: ""))
        XCTAssertEqual(files.reads, ["a.csv", "b.csv"])

        let bad = TraceReport.run(arguments: ["summarize", "a.csv", "bad.csv"], readFile: files.read)
        XCTAssertEqual(bad.exitCode, TraceReport.ExitCode.dataError)
        XCTAssertEqual(bad.standardError, "topspot-trace: bad.csv line 1: not a topspot-trace CSV header\n")

        XCTAssertEqual(TraceReport.run(arguments: ["summarize"], readFile: files.read).exitCode, TraceReport.ExitCode.usage)
        XCTAssertEqual(TraceReport.run(arguments: ["summarize", "a.csv", "a.csv"], readFile: files.read).exitCode,
                       TraceReport.ExitCode.usage)
        XCTAssertEqual(TraceReport.run(arguments: ["summarize", "nope.csv"], readFile: files.read).exitCode,
                       TraceReport.ExitCode.noInput)

        let none = TraceReport.run(arguments: [], readFile: files.read)
        XCTAssertEqual(none.exitCode, TraceReport.ExitCode.usage)
        XCTAssertTrue(none.standardError.hasPrefix("usage:"))
        let help = TraceReport.run(arguments: ["help"], readFile: files.read)
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertEqual(help.standardOutput, TraceReport.usage)
        XCTAssertTrue(help.standardOutput.contains("control, hb5, hb15, hb30, hb60, listener, rediscovery, bleTrigger, warmSession"))
    }
}
