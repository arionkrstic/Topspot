import Foundation
import XCTest
import TopspotCore

/// T1.4: BLE flow, credit-mode and path events from a real `BLEFlowEndpoint` pair, through
/// `BLEFlowTraceGate` and `TraceRecorder`, to `topspot-trace`'s report. The link is simulated
/// (one step a second, a fixed number of fragments per step each way); nothing here is a
/// device measurement.
final class TraceFlowTests: XCTestCase {
    private let fragmentsPerStep = 40

    /// Moves up to `limit` fragments from one end to the other.
    private func pump(_ from: inout BLEFlowEndpoint, into to: inout BLEFlowEndpoint,
                      limit: Int, now: TimeInterval) throws {
        var moved = 0
        while moved < limit, let fragment = from.nextFragment() {
            moved += 1
            _ = try to.receive(fragment, now: now)
        }
    }

    private struct Run {
        var macTrace: TraceRecorder
        var phoneTrace: TraceRecorder
        var mac: BLEFlowEndpoint
        var phone: BLEFlowEndpoint
    }

    /// The Mac uploads 3000 bytes a second from 5 s to 34 s; the iPhone reads at once. Both
    /// ends sample every second through a 2 s gate, as the apps would.
    private func simulate() throws -> Run {
        var mac = BLEFlowEndpoint(maximumWriteLength: 185, creditMode: .plaintext)
        var phone = BLEFlowEndpoint(maximumWriteLength: 185, creditMode: .plaintext)
        var macTrace = TraceRecorder(origin: 0)
        var phoneTrace = TraceRecorder(origin: 0)
        var macGate = BLEFlowTraceGate(interval: 2)
        var phoneGate = BLEFlowTraceGate(interval: 2)

        phoneTrace.record(.pathAccepted(.peerToPeer, for: .peerWiFi), now: 0.2)
        macTrace.record(.dataLinkReady(.bluetooth), now: 0.5)
        phoneTrace.record(.dataLinkReady(.bluetooth), now: 0.5)
        macTrace.record(.creditMode(.plaintext), now: 0.6)
        phoneTrace.record(.creditMode(.plaintext), now: 0.6)

        for second in 0..<60 {
            let now = Double(second)
            if (5..<35).contains(second) {
                XCTAssertTrue(try mac.enqueueDataStream(Data(repeating: UInt8(second), count: 3000), now: now))
            }
            try pump(&mac, into: &phone, limit: fragmentsPerStep, now: now)
            while phone.readData() != nil {}
            try pump(&phone, into: &mac, limit: fragmentsPerStep, now: now)
            while mac.readData() != nil {}

            let macSample = BLEFlowSample(mac.metrics(now: now))
            if macGate.shouldRecord(macSample, now: now) { macTrace.record(.bleFlow(macSample), now: now) }
            let phoneSample = BLEFlowSample(phone.metrics(now: now))
            if phoneGate.shouldRecord(phoneSample, now: now) { phoneTrace.record(.bleFlow(phoneSample), now: now) }
        }
        return Run(macTrace: macTrace, phoneTrace: phoneTrace, mac: mac, phone: phone)
    }

    func testRecordedFlowMatchesTheEndpointsCounters() throws {
        let run = try simulate()
        let macFinal = run.mac.metrics(now: 60)
        let phoneFinal = run.phone.metrics(now: 60)
        XCTAssertEqual(macFinal.dataBytesSent, 90_000, "precondition: every write fitted and was sent")
        XCTAssertEqual(phoneFinal.dataBytesReceived, 90_000)

        let trial = TraceReport.analyzeTrial(clientJSONLines: run.macTrace.exportJSONLines(),
                                             gatewayJSONLines: run.phoneTrace.exportJSONLines())
        XCTAssertEqual(trial.client.rejected, 0)
        XCTAssertEqual(trial.gateway?.rejected, 0)
        XCTAssertEqual(trial.offsetSource, .estimated(.bluetooth))

        let mac = trial.clientFlow
        let phone = try XCTUnwrap(trial.gatewayFlow)
        XCTAssertEqual(mac.creditModes, ["plaintext"])
        XCTAssertEqual(phone.creditModes, ["plaintext"])
        XCTAssertEqual(mac.bytesSent, macFinal.dataBytesSent)
        XCTAssertEqual(phone.bytesReceived, phoneFinal.dataBytesReceived)
        XCTAssertEqual(mac.grantsReceived, UInt64(macFinal.grantsReceived))
        XCTAssertEqual(phone.grantsSent, UInt64(phoneFinal.grantsSent))
        XCTAssertEqual(mac.controlBytesSent, macFinal.controlBytesSent)
        XCTAssertEqual(phone.controlBytesSent, phoneFinal.controlBytesSent)
        XCTAssertEqual(mac.counterResets, 0)
        XCTAssertEqual(mac.unusableEntries, 0)

        // One upload run, sampled every 2 s from 5 s; the gate's closing samples at 2 s and
        // 37 s bound it, and its interior moves 3000 B/s exactly.
        XCTAssertEqual(mac.runs.count, 1)
        let upload = mac.runs[0]
        XCTAssertEqual(upload.start, 2, accuracy: 1e-9)
        XCTAssertEqual(upload.end, 35, accuracy: 1e-9)
        XCTAssertEqual(upload.bytesSent, 90_000)
        XCTAssertEqual(upload.interiorIntervals, 14)
        XCTAssertEqual(try XCTUnwrap(upload.sustainedSendRate), 3000, accuracy: 1e-9)
        XCTAssertEqual(phone.runs.count, 1)
        XCTAssertEqual(try XCTUnwrap(phone.runs[0].sustainedReceiveRate), 3000, accuracy: 1e-9)

        XCTAssertEqual(phone.paths.count, 1)
        XCTAssertEqual(phone.paths.first?.entry, TraceEntry(t: 0.2, kind: "pathAccepted", value: "peerToPeer for peerWiFi"))
    }

    func testReportShowsFlowRunsAndPaths() throws {
        let run = try simulate()
        let trial = TraceReport.analyzeTrial(clientJSONLines: run.macTrace.exportJSONLines(),
                                             gatewayJSONLines: run.phoneTrace.exportJSONLines())
        let markdown = TraceReport.markdown(trial)
        let lines = Set(markdown.split(separator: "\n").map(String.init))
        for line in [
            "## BLE flow and data-link paths",
            "| Credit mode | `plaintext` | `plaintext` |",
            "| Data sent (B) | 90000 | 0 |",
            "| Data received (B) | 0 | 90000 |",
            "| iPhone | 0.200 | accepted | `peerToPeer for peerWiFi` |",
        ] {
            XCTAssertTrue(lines.contains(line), line)
        }
        XCTAssertTrue(markdown.contains("| Mac | 1 | 2.000 | 35.000 | 90000 | 0 | 3000 | 0 | 14 |"), markdown)
        XCTAssertTrue(markdown.contains("iPhone times are on the Mac timeline."))
        XCTAssertEqual(markdown, TraceReport.markdown(trial), "deterministic")

        let csv = TraceReport.flowCSV(trial)
        let rows = csv.split(separator: "\n").map(String.init)
        XCTAssertEqual(rows.first, TraceReport.flowCSVHeader.joined(separator: ","))
        XCTAssertTrue(rows.contains { $0.hasPrefix("side,unspecified,unspecified,client,,,,90000,0,") }, csv)
        XCTAssertTrue(rows.contains { $0.hasPrefix("run,unspecified,unspecified,client,1,2.000,35.000,90000,0,") }, csv)
        XCTAssertTrue(rows.allSatisfy { $0.split(separator: ",", omittingEmptySubsequences: false).count == TraceReport.flowCSVHeader.count })
        XCTAssertEqual(TraceReport.screen(jsonLines: csv).rejectedCount, 0, "the CSV holds nothing the screen refuses")
    }

    func testFlowCSVCommandAndFormatChoice() throws {
        let run = try simulate()
        let files: [String: String] = ["mac.jsonl": run.macTrace.exportJSONLines(),
                                       "phone.jsonl": run.phoneTrace.exportJSONLines()]
        let read: (String) throws -> String = { path in
            guard let text = files[path] else { throw TraceReport.InputError("no such file") }
            return text
        }
        let result = TraceReport.run(arguments: ["analyze", "--mac", "mac.jsonl", "--phone", "phone.jsonl", "--format", "flowcsv"],
                                     readFile: read)
        XCTAssertEqual(result.exitCode, TraceReport.ExitCode.success)
        let trial = TraceReport.analyzeTrial(clientJSONLines: try read("mac.jsonl"), gatewayJSONLines: try read("phone.jsonl"))
        XCTAssertEqual(result.standardOutput, TraceReport.flowCSV(trial))
        XCTAssertTrue(TraceReport.usage.contains("markdown|csv|flowcsv"))
    }

    func testTracesWithoutFlowEntriesSaySo() {
        var mac = TraceRecorder(origin: 0)
        mac.record(status: .online(.peerWiFi), now: 1)
        let trial = TraceReport.analyzeTrial(clientJSONLines: mac.exportJSONLines(), gatewayJSONLines: nil)
        XCTAssertTrue(trial.clientFlow.isEmpty)
        XCTAssertNil(trial.gatewayFlow)
        let markdown = TraceReport.markdown(trial)
        XCTAssertTrue(markdown.contains("No `bleFlow`, `bleGrants`, `creditMode`, `pathAccepted` or `path` entries in the Mac trace."))
        XCTAssertFalse(markdown.contains("### Runs"))
        XCTAssertEqual(TraceReport.flowCSV(trial), TraceReport.flowCSVHeader.joined(separator: ",")
                       + "\nside,unspecified,unspecified,client,,,,0,0,,,,,0,0,0,0,0,0,0.000,,0\n")
    }

    private func outageTrace(withFlow: Bool) -> String {
        var trace = TraceRecorder(origin: 0)
        trace.record(status: .online(.bluetooth), now: 1)
        if withFlow { trace.record(.bleFlow(BLEFlowSample(dataBytesSent: 10)), now: 2) }
        trace.record(status: .offline(.controlLost), now: 3)
        if withFlow { trace.record(.creditMode(.sealed), now: 3.5) }
        trace.record(status: .online(.bluetooth), now: 5)
        if withFlow { trace.record(.bleFlow(BLEFlowSample(dataBytesSent: 20, isCreditStalled: true)), now: 6) }
        trace.record(.queue(bytes: 0, oldestAge: 0), now: 8)
        return trace.exportJSONLines()
    }

    func testFlowEntriesDoNotChangeOutages() {
        let a = TraceReport.analyzeTrial(clientJSONLines: outageTrace(withFlow: false), gatewayJSONLines: nil)
        let b = TraceReport.analyzeTrial(clientJSONLines: outageTrace(withFlow: true), gatewayJSONLines: nil)
        XCTAssertEqual(a.analysis.outages, b.analysis.outages)
        XCTAssertEqual(a.analysis.totalOnlineTime, b.analysis.totalOnlineTime, accuracy: 1e-9)
        XCTAssertEqual(b.clientFlow.creditModes, ["sealed"])
        XCTAssertEqual(b.clientFlow.bytesSent, 20)
    }
}
