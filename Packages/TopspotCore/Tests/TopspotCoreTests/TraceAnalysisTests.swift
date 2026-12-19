import Foundation
import XCTest
import TopspotCore

/// One exported trace line, encoded as `TraceRecorder.exportJSONLines` writes it. Shared with
/// `TraceReportTests`.
func traceLine(_ t: Double, _ kind: String, _ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try! encoder.encode(TraceEntry(t: t, kind: kind, value: value))
    return String(decoding: data, as: UTF8.self)
}

func traceLines(_ items: [(Double, String, String)]) -> String {
    items.map { traceLine($0.0, $0.1, $0.2) }.joined(separator: "\n")
}

private let analysisAccuracy = 1e-9

final class TraceAnalysisTests: XCTestCase {
    /// Three outages: data link, control, then cellular (censored at the end of the trace).
    private let threeOutages: [(Double, String, String)] = [
        (0, "status", "connectingControl"),
        (1, "status", "online(peerWiFi)"),
        (10, "status", "offline(dataPathFailed(peerWiFi))"),
        (14.5, "status", "online(peerWiFi)"),
        (15, "resume", "2"),
        (30, "status", "controlRecovering(none, attempt 1)"),
        (32, "status", "controlRecovering(none, attempt 2)"),
        (37, "status", "online(peerWiFi)"),
        (40, "status", "offline(noCellular)"),
        (50, "queue", "0 bytes, oldest 0.0 s"),
    ]

    func testSeveralOutagesWithExactDurations() {
        let report = TraceAnalysis.analyze(clientJSONLines: traceLines(threeOutages), gatewayJSONLines: nil)
        XCTAssertEqual(report.outageCount, 3)
        XCTAssertEqual(report.outages.map(\.start), [10, 30, 40])
        XCTAssertEqual(report.outages.map(\.end), [14.5, 37, 50])
        XCTAssertEqual(report.outages[0].duration, 4.5, accuracy: analysisAccuracy)
        XCTAssertEqual(report.outages[1].duration, 7, accuracy: analysisAccuracy)
        XCTAssertEqual(report.outages[2].duration, 10, accuracy: analysisAccuracy)
        XCTAssertEqual(report.outages.map(\.endReason), [.recovered, .recovered, .observationEnded])
        XCTAssertEqual(report.outages.map(\.firstFailure), [.dataLink, .control, .cellular])
        XCTAssertEqual(report.recoveredCount, 2)
        XCTAssertEqual(report.censoredCount, 1)

        // Online 1→10, 14.5→30, 37→40.
        XCTAssertEqual(report.totalOnlineTime, 27.5, accuracy: analysisAccuracy)
        XCTAssertEqual(report.observedTime, 50, accuracy: analysisAccuracy)

        // Only recovered outages count as reconnect samples; two is below the p95 threshold.
        XCTAssertEqual(report.reconnect.count, 2)
        XCTAssertEqual(report.reconnect.median ?? -1, 5.75, accuracy: analysisAccuracy)
        XCTAssertNil(report.reconnect.p95)
        XCTAssertEqual(report.reconnect.minimum, 4.5)
        XCTAssertEqual(report.reconnect.maximum, 7)

        XCTAssertEqual(report.outages[0].timeToFirstData ?? -1, 0.5, accuracy: analysisAccuracy)
        XCTAssertNil(report.outages[1].timeToFirstData)
        XCTAssertNil(report.outages[2].timeToFirstData)
        XCTAssertEqual(report.firstData.count, 1)
        XCTAssertEqual(report.clientMalformedLines, 0)
    }

    func testUnorderedAndMalformedLinesAreSortedCountedAndSkipped() {
        var shuffled = threeOutages.map { traceLine($0.0, $0.1, $0.2) }
        shuffled.reverse()
        shuffled.insert("not json", at: 2)
        shuffled.insert(#"{"t":1}"#, at: 4)
        shuffled.insert("", at: 5)
        shuffled.insert("   ", at: 6)
        shuffled.insert(#"{"t":-1,"kind":"status","value":"stopped"}"#, at: 7)
        shuffled.insert("[1,2,3]", at: 8)
        shuffled.append(#"{"t":3,"kind":"sta"#)
        let text = shuffled.joined(separator: "\n") + "\n"

        let parsed = TraceAnalysis.parse(jsonLines: text)
        XCTAssertEqual(parsed.malformedLines, 5)
        XCTAssertEqual(parsed.entries.count, threeOutages.count)
        XCTAssertEqual(parsed.entries.map(\.t), threeOutages.map { $0.0 })
        // Reversed: every line after the first valid one is earlier than the maximum so far.
        XCTAssertEqual(parsed.outOfOrderLines, threeOutages.count - 1)

        let ordered = TraceAnalysis.analyze(clientJSONLines: traceLines(threeOutages), gatewayJSONLines: nil)
        let report = TraceAnalysis.analyze(clientJSONLines: text, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages, ordered.outages)
        XCTAssertEqual(report.totalOnlineTime, ordered.totalOnlineTime, accuracy: analysisAccuracy)
        XCTAssertEqual(report.clientMalformedLines, 5)
        XCTAssertEqual(report.clientOutOfOrderLines, threeOutages.count - 1)
    }

    func testEqualTimesKeepFileOrder() {
        let text = traceLines([(5, "status", "online(bluetooth)"), (5, "status", "offline(noCellular)"), (9, "status", "online(bluetooth)")])
        let report = TraceAnalysis.analyze(clientJSONLines: text, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages.count, 1)
        XCTAssertEqual(report.outages[0].start, 5)
        XCTAssertEqual(report.outages[0].duration, 4, accuracy: analysisAccuracy)
        XCTAssertEqual(report.totalOnlineTime, 0, accuracy: analysisAccuracy)
    }

    // MARK: - Two ends and clock offset

    private let client: [(Double, String, String)] = [
        (0, "status", "connectingControl"),
        (6, "dataLinkReady", "peerWiFi"),
        (6, "status", "online(peerWiFi)"),
        (20, "status", "offline(dataPathFailed(peerWiFi))"),
        (26, "status", "online(peerWiFi)"),
        (30, "resume", "1"),
        (40, "status", "stopped"),
    ]
    /// The gateway's trace started 5 s after the client's.
    private let gateway: [(Double, String, String)] = [
        (0, "lifecycle", "foreground"),
        (1, "dataLinkReady", "peerWiFi"),
        (10, "lifecycle", "locked"),
        (13.5, "cellular", "unavailable"),
        (21, "cellular", "available"),
    ]

    func testOffsetEstimateFromSharedEvent() {
        let c = TraceAnalysis.parse(jsonLines: traceLines(client))
        let g = TraceAnalysis.parse(jsonLines: traceLines(gateway))
        XCTAssertEqual(TraceAnalysis.estimateOffset(client: c, gateway: g, kind: "dataLinkReady", value: "peerWiFi"), 5)
        XCTAssertNil(TraceAnalysis.estimateOffset(client: c, gateway: g, kind: "dataLinkReady", value: "usb"))
    }

    func testAlignedGatewayEventDecidesTheFirstFailingLayer() {
        var options = TraceAnalysis.Options()
        options.failureLookback = 5
        options.gatewayOffset = 5
        let report = TraceAnalysis.analyze(clientJSONLines: traceLines(client), gatewayJSONLines: traceLines(gateway), options: options)

        XCTAssertEqual(report.outages.count, 1)
        let outage = report.outages[0]
        XCTAssertEqual(outage.start, 20)
        XCTAssertEqual(outage.duration, 6, accuracy: analysisAccuracy)
        // Cellular loss on the phone (13.5 + 5 = 18.5) precedes the client's data path failure at 20.
        XCTAssertEqual(outage.firstFailure, .cellular)
        XCTAssertEqual(outage.firstFailureEvent?.side, .gateway)
        XCTAssertEqual(outage.firstFailureEvent?.time ?? -1, 18.5, accuracy: analysisAccuracy)
        XCTAssertEqual(outage.gatewayLifecycleAtStart, "locked")
        XCTAssertEqual(outage.timeToFirstData ?? -1, 4, accuracy: analysisAccuracy)
        // Online 6→20 and 26→40 (stopped by the user at 40, not an outage).
        XCTAssertEqual(report.totalOnlineTime, 28, accuracy: analysisAccuracy)
        XCTAssertEqual(report.timeline.count, client.count + gateway.count)
        XCTAssertEqual(report.timeline.map(\.time), report.timeline.map(\.time).sorted())

        // Without the offset the cellular loss lands at 13.5, outside the 5 s lookback.
        options.gatewayOffset = 0
        let unaligned = TraceAnalysis.analyze(clientJSONLines: traceLines(client), gatewayJSONLines: traceLines(gateway), options: options)
        XCTAssertEqual(unaligned.outages[0].firstFailure, .dataLink)
        XCTAssertEqual(unaligned.outages[0].firstFailureEvent?.side, .client)
    }

    func testNegativeOffsetMovesGatewayEarlier() {
        let c = TraceAnalysis.parse(jsonLines: traceLines([(10, "status", "online(bluetooth)")]))
        let g = TraceAnalysis.parse(jsonLines: traceLines([(12.25, "lifecycle", "background")]))
        let aligned = TraceAnalysis.align(client: c, gateway: g, gatewayOffset: -4)
        XCTAssertEqual(aligned.map(\.side), [.gateway, .client])
        XCTAssertEqual(aligned[0].time, 8.25, accuracy: analysisAccuracy)
    }

    func testSimultaneousIndicatorsFromTwoLayersAreAmbiguous() {
        let c = traceLines([(0, "status", "online(peerWiFi)"), (10, "status", "offline(noCellular)"), (12, "status", "online(peerWiFi)")])
        let g = traceLines([(10, "dataLinkFailed", "peerWiFi")])
        let report = TraceAnalysis.analyze(clientJSONLines: c, gatewayJSONLines: g)
        XCTAssertEqual(report.outages[0].firstFailure, .ambiguous)
    }

    func testOutageWithoutIndicatorIsUnknown() {
        let c = traceLines([(0, "status", "online(peerWiFi)"), (5, "status", "authenticating"), (8, "status", "online(peerWiFi)")])
        let report = TraceAnalysis.analyze(clientJSONLines: c, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages[0].firstFailure, .unknown)
        XCTAssertNil(report.outages[0].firstFailureEvent)
        XCTAssertEqual(report.outages[0].duration, 3, accuracy: analysisAccuracy)
    }

    // MARK: - Status semantics

    func testControlRecoveryWithFlowingDataIsOnlineUntilDataStops() {
        let c = traceLines([
            (0, "status", "online(peerWiFi)"),
            (10, "status", "controlRecovering(peerWiFi, attempt 1)"),
            (12, "status", "controlRecovering(none, attempt 2)"),
            (15, "status", "online(peerWiFi)"),
            (20, "status", "online(peerWiFi)"),
        ])
        let report = TraceAnalysis.analyze(clientJSONLines: c, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages.count, 1)
        XCTAssertEqual(report.outages[0].start, 12)
        XCTAssertEqual(report.outages[0].duration, 3, accuracy: analysisAccuracy)
        XCTAssertEqual(report.outages[0].firstFailure, .control)
        XCTAssertEqual(report.outages[0].firstFailureEvent?.time, 10)
        XCTAssertEqual(report.totalOnlineTime, 17, accuracy: analysisAccuracy)
    }

    func testUserStopIsNotAnOutageAndEndsOneInProgress() {
        let c = traceLines([
            (0, "status", "online(bluetooth)"),
            (5, "status", "stopped"),
            (6, "status", "connectingControl"),
            (8, "status", "online(bluetooth)"),
            (10, "status", "offline(controlLost)"),
            (13, "status", "stopped"),
            (20, "status", "connectingControl"),
        ])
        let report = TraceAnalysis.analyze(clientJSONLines: c, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages.count, 1)
        XCTAssertEqual(report.outages[0].endReason, .stoppedByUser)
        XCTAssertEqual(report.outages[0].duration, 3, accuracy: analysisAccuracy)
        XCTAssertEqual(report.reconnect.count, 0)
        XCTAssertEqual(report.totalOnlineTime, 7, accuracy: analysisAccuracy)
        XCTAssertEqual(report.observedTime, 20, accuracy: analysisAccuracy)
    }

    func testZeroStreamResumeIsNotData() {
        let c = traceLines([
            (0, "status", "online(peerWiFi)"),
            (1, "status", "offline(dataPathFailed(peerWiFi))"),
            (2, "status", "online(peerWiFi)"),
            (3, "resume", "0"),
            (4.75, "resume", "3"),
        ])
        let report = TraceAnalysis.analyze(clientJSONLines: c, gatewayJSONLines: nil)
        XCTAssertEqual(report.outages[0].timeToFirstData ?? -1, 2.75, accuracy: analysisAccuracy)
    }

    func testObservationEndCutsLaterEventsAndCensors() {
        var options = TraceAnalysis.Options()
        options.observationEnd = 35
        let report = TraceAnalysis.analyze(clientJSONLines: traceLines(threeOutages), gatewayJSONLines: nil, options: options)
        XCTAssertEqual(report.outages.count, 2)
        XCTAssertEqual(report.outages[1].endReason, .observationEnded)
        XCTAssertEqual(report.outages[1].duration, 5, accuracy: analysisAccuracy)
        XCTAssertEqual(report.reconnect.count, 1)
        XCTAssertEqual(report.totalOnlineTime, 24.5, accuracy: analysisAccuracy)
        XCTAssertEqual(report.observedTime, 35, accuracy: analysisAccuracy)
    }

    func testRecorderExportRoundTrips() {
        var recorder = TraceRecorder(origin: 100)
        recorder.record(status: .connectingControl, now: 100)
        recorder.record(status: .online(.peerWiFi), now: 102)
        recorder.record(status: .controlRecovering(dataStillFlowing: nil, attempt: 1), now: 110)
        recorder.record(status: .online(.peerWiFi), now: 112.5)
        recorder.record(.resume(streams: 2), now: 113)
        let report = TraceAnalysis.analyze(clientJSONLines: recorder.exportJSONLines(), gatewayJSONLines: nil)
        XCTAssertEqual(report.clientMalformedLines, 0)
        XCTAssertEqual(report.outages.count, 1)
        XCTAssertEqual(report.outages[0].start, 10)
        XCTAssertEqual(report.outages[0].duration, 2.5, accuracy: analysisAccuracy)
        XCTAssertEqual(report.outages[0].firstFailure, .control)
        XCTAssertEqual(report.outages[0].timeToFirstData ?? -1, 0.5, accuracy: analysisAccuracy)
    }

    func testEmptyAndGarbageInputNeverCrash() {
        let empty = TraceAnalysis.analyze(clientJSONLines: "", gatewayJSONLines: "")
        XCTAssertEqual(empty.outageCount, 0)
        XCTAssertEqual(empty.totalOnlineTime, 0)
        XCTAssertEqual(empty.reconnect.count, 0)
        XCTAssertNil(empty.reconnect.median)

        let garbage = TraceAnalysis.analyze(clientJSONLines: "{\n}\n\u{0}\n{\"t\":\"x\",\"kind\":1,\"value\":2}", gatewayJSONLines: "nope")
        XCTAssertEqual(garbage.clientMalformedLines, 4)
        XCTAssertEqual(garbage.gatewayMalformedLines, 1)
        XCTAssertEqual(garbage.outageCount, 0)
    }

    // MARK: - Statistics

    func testSmallSampleReportsRangeNotP95() {
        let summary = TraceAnalysis.summarize([3, 1, 2], minimumSamplesForP95: 20)
        XCTAssertEqual(summary.count, 3)
        XCTAssertEqual(summary.median, 2)
        XCTAssertNil(summary.p95)
        XCTAssertEqual(summary.minimum, 1)
        XCTAssertEqual(summary.maximum, 3)
    }

    func testNearestRankP95() {
        let twenty = (1...20).map { Double($0) }
        let s20 = TraceAnalysis.summarize(Array(twenty.reversed()), minimumSamplesForP95: 20)
        XCTAssertEqual(s20.median, 10.5)
        XCTAssertEqual(s20.p95, 19)       // rank ceil(19.0) = 19

        let s21 = TraceAnalysis.summarize((1...21).map { Double($0) }, minimumSamplesForP95: 20)
        XCTAssertEqual(s21.median, 11)
        XCTAssertEqual(s21.p95, 20)       // rank ceil(19.95) = 20

        let s40 = TraceAnalysis.summarize((1...40).map { Double($0) }, minimumSamplesForP95: 20)
        XCTAssertEqual(s40.p95, 38)       // rank ceil(38.0) = 38, exact

        XCTAssertNil(TraceAnalysis.summarize((1...19).map { Double($0) }, minimumSamplesForP95: 20).p95)
        XCTAssertEqual(TraceAnalysis.summarize([4], minimumSamplesForP95: 1).p95, 4)
    }

    func testStatusClassification() {
        XCTAssertEqual(TraceAnalysis.statusClass("online(usb)"), .online)
        XCTAssertEqual(TraceAnalysis.statusClass("controlRecovering(bluetooth, attempt 3)"), .online)
        XCTAssertEqual(TraceAnalysis.statusClass("controlRecovering(none, attempt 3)"), .notOnline)
        XCTAssertEqual(TraceAnalysis.statusClass("controlConnected"), .notOnline)
        XCTAssertEqual(TraceAnalysis.statusClass("stopped"), .stopped)
        XCTAssertEqual(TraceAnalysis.failureLayer(of: TraceEntry(t: 0, kind: "bluetooth", value: "poweredOff")), .control)
        XCTAssertEqual(TraceAnalysis.failureLayer(of: TraceEntry(t: 0, kind: "lifecycle", value: "listenerFailed")), .dataLink)
        XCTAssertEqual(TraceAnalysis.failureLayer(of: TraceEntry(t: 0, kind: "status", value: "offline(transportUnavailable)")), .dataLink)
        XCTAssertNil(TraceAnalysis.failureLayer(of: TraceEntry(t: 0, kind: "lifecycle", value: "locked")))
        XCTAssertNil(TraceAnalysis.failureLayer(of: TraceEntry(t: 0, kind: "cellular", value: "available")))
    }

    // MARK: BLE flow (T1.4)

    private func flow(_ t: Double, tx: Int, stalls: Int = 0, queue: Int = 0, age: String = "0.0",
                      grants: (Int, Int), control: (Int, Int)) -> [(Double, String, String)] {
        [(t, "bleFlow", "tx \(tx), rx 0, queue \(queue), age \(age) s, stalls \(stalls)"),
         (t, "bleGrants", "grants tx/rx \(grants.0)/\(grants.1), control bytes tx/rx \(control.0)/\(control.1)")]
    }

    /// A Mac sending: one bulk run (0-20 s), an idle gap, a reset at 50 s and a short run.
    private var flowTrace: String {
        var items: [(Double, String, String)] = [(0, "creditMode", "awaiting")]
        items += flow(0, tx: 0, grants: (1, 1), control: (14, 14))
        items += [(1, "creditMode", "sealed"), (1.5, "creditMode", "sealed")]
        items += flow(10, tx: 1000, stalls: 1, grants: (1, 1), control: (14, 14))
        items += flow(12, tx: 3000, stalls: 1, grants: (1, 2), control: (14, 28))
        items += flow(14, tx: 5000, stalls: 2, queue: 8192, age: "0.5", grants: (1, 3), control: (14, 42))
        items += flow(16, tx: 7000, stalls: 2, age: "1.25", grants: (1, 4), control: (14, 56))
        items += flow(20, tx: 7500, stalls: 2, grants: (1, 4), control: (14, 56))
        items += [(30, "bleFlow", "tx 5, rx"), (35, "bleGrants", "grants tx/rx 1/4, control bytes tx/rx 14/56")]
        items += flow(40, tx: 7500, stalls: 2, grants: (1, 4), control: (14, 56))
        items += [(41, "pathAccepted", "peerToPeer for peerWiFi"), (42, "path", "infrastructureWiFi for peerWiFi"),
                  (43, "pathAccepted", "wlan0 for peerWiFi"), (44, "creditMode", "bogus")]
        items += flow(50, tx: 100, grants: (0, 0), control: (0, 0))
        items += flow(52, tx: 300, grants: (1, 1), control: (14, 14))
        return traceLines(items)
    }

    func testFlowValuesParseStrictly() {
        XCTAssertEqual(TraceAnalysis.parseBLEFlow("tx 1, rx 2, queue 3, age 0.5 s, stalls 4, stalled"),
                       TraceAnalysis.BLEFlowFigures(sent: 1, received: 2, queued: 3, oldestQueuedAge: 0.5, stalls: 4, stalled: true))
        XCTAssertEqual(TraceAnalysis.parseBLEFlow("tx 0, rx 0, queue 0, age 0.0 s, stalls 0")?.stalled, false)
        XCTAssertEqual(TraceAnalysis.parseBLEFlow("tx 999999999999, rx 999999999999, queue 999999999, age 99999.999 s, stalls 999999999, stalled")?.sent,
                       999_999_999_999)
        for bad in ["", "tx 1", "tx -1, rx 2, queue 3, age 0.5 s, stalls 4", "tx 1, rx 2, queue 3, age nan s, stalls 4",
                    "tx 1, rx 2, queue 3, age 1e5 s, stalls 4", "tx 1, rx 2, queue 3, age 1.2.3 s, stalls 4",
                    "tx 1, rx 2, queue 3, age 0.5 s, stalls 4, stalled, x", "tx 1, rx 2, queue 3, age 0.5 s, stalls 4, idle",
                    "tx 99999999999999999999, rx 2, queue 3, age 0.5 s, stalls 4",
                    "tx 1, rx 2, queue 3, age  s, stalls 4", "rx 1, tx 2, queue 3, age 0.5 s, stalls 4"] {
            XCTAssertNil(TraceAnalysis.parseBLEFlow(bad), bad)
        }
        XCTAssertEqual(TraceAnalysis.parseBLEGrants("grants tx/rx 1/2, control bytes tx/rx 3/4"),
                       TraceAnalysis.BLEGrantFigures(grantsSent: 1, grantsReceived: 2, controlBytesSent: 3, controlBytesReceived: 4))
        for bad in ["grants tx/rx 1/, control bytes tx/rx 3/4", "grants tx/rx 1/2/3, control bytes tx/rx 3/4",
                    "grants tx/rx 1/2", "grants 1/2, control bytes tx/rx 3/4"] {
            XCTAssertNil(TraceAnalysis.parseBLEGrants(bad), bad)
        }
        XCTAssertTrue(TraceAnalysis.isPathValue("peerToPeer for peerWiFi"))
        XCTAssertFalse(TraceAnalysis.isPathValue("awdl0 for peerWiFi"))
        XCTAssertFalse(TraceAnalysis.isPathValue("peerToPeer for wifi"))
    }

    func testFlowRunsTotalsAndResets() throws {
        let side = TraceAnalysis.bleFlow(of: TraceAnalysis.parse(jsonLines: flowTrace), side: .client)
        XCTAssertEqual(side.samples, 9)
        XCTAssertEqual(side.unusableEntries, 4, "a bad bleFlow, an orphan bleGrants, a bad pathAccepted, a bad creditMode")
        XCTAssertEqual(side.counterResets, 1)
        XCTAssertEqual(side.creditModes, ["awaiting", "sealed"])
        XCTAssertEqual(side.bytesSent, 7800, "7500 on the first link, 300 after the reset")
        XCTAssertEqual(side.bytesReceived, 0)
        XCTAssertEqual(side.grantsSent, 2)
        XCTAssertEqual(side.grantsReceived, 5)
        XCTAssertEqual(side.controlBytesSent, 28)
        XCTAssertEqual(side.controlBytesReceived, 70)
        XCTAssertEqual(side.creditStalls, 2)
        XCTAssertEqual(side.peakQueuedBytes, 8192)
        XCTAssertEqual(side.peakOldestQueuedAge, 1.25, accuracy: analysisAccuracy)
        XCTAssertEqual(side.paths.map { $0.entry.kind }, ["pathAccepted", "path"])

        XCTAssertEqual(side.runs.count, 2)
        let bulk = side.runs[0]
        XCTAssertEqual(bulk.start, 0, accuracy: analysisAccuracy)
        XCTAssertEqual(bulk.end, 20, accuracy: analysisAccuracy)
        XCTAssertEqual(bulk.bytesSent, 7500)
        XCTAssertEqual(bulk.intervals, 5)
        XCTAssertEqual(bulk.interiorIntervals, 3)
        XCTAssertEqual(try XCTUnwrap(bulk.sustainedSendRate), 1000, accuracy: analysisAccuracy, "6000 B over 6 s")
        XCTAssertEqual(try XCTUnwrap(bulk.sustainedReceiveRate), 0, accuracy: analysisAccuracy)
        XCTAssertEqual(bulk.grantsSent, 0)
        XCTAssertEqual(bulk.grantsReceived, 3)
        XCTAssertEqual(bulk.controlBytesReceived, 42)
        XCTAssertEqual(bulk.creditStalls, 2)
        XCTAssertEqual(bulk.peakQueuedBytes, 8192)

        let short = side.runs[1]
        XCTAssertEqual(short.start, 40, accuracy: analysisAccuracy)
        XCTAssertEqual(short.end, 52, accuracy: analysisAccuracy)
        XCTAssertEqual(short.bytesSent, 300)
        XCTAssertEqual(short.intervals, 2)
        XCTAssertEqual(short.interiorIntervals, 0)
        XCTAssertNil(short.sustainedSendRate, "fewer than three intervals: no sustained rate")
        XCTAssertEqual(short.grantsSent, 1)
        XCTAssertEqual(short.controlBytesSent, 14)
    }

    func testFlowOffsetEndAndMissingGrants() {
        let lines = traceLines([
            (0, "bleFlow", "tx 0, rx 0, queue 0, age 0.0 s, stalls 0"),
            (1, "bleFlow", "tx 0, rx 100, queue 0, age 0.0 s, stalls 0"),
            (2, "bleFlow", "tx 0, rx 300, queue 0, age 0.0 s, stalls 0"),
            (3, "bleFlow", "tx 0, rx 600, queue 0, age 0.0 s, stalls 0"),
            (4, "bleFlow", "tx 0, rx 700, queue 0, age 0.0 s, stalls 0"),
            (9, "bleFlow", "tx 0, rx 900, queue 0, age 0.0 s, stalls 0"),
        ])
        let side = TraceAnalysis.bleFlow(of: TraceAnalysis.parse(jsonLines: lines), side: .gateway, offset: 2, end: 6)
        XCTAssertEqual(side.samples, 5, "the sample at 9 + 2 = 11 s is after the end")
        XCTAssertEqual(side.bytesReceived, 700)
        XCTAssertEqual(side.runs.count, 1)
        XCTAssertEqual(side.runs[0].start, 2, accuracy: analysisAccuracy)
        XCTAssertEqual(side.runs[0].end, 6, accuracy: analysisAccuracy)
        XCTAssertEqual(side.runs[0].sustainedReceiveRate ?? -1, 250, accuracy: analysisAccuracy, "500 B over 2 s")
        XCTAssertNil(side.runs[0].grantsReceived, "no bleGrants entries")
        XCTAssertEqual(side.grantsSent, 0)
    }

    func testFlowAnalysisNeverCrashesOnHostileCounters() {
        let lines = traceLines([
            (0, "bleFlow", "tx 18446744073709551615, rx 18446744073709551615, queue 0, age 0.0 s, stalls 18446744073709551615"),
            (1, "bleFlow", "tx 1, rx 1, queue 0, age 0.0 s, stalls 1"),
            (2, "bleFlow", "tx 18446744073709551615, rx 18446744073709551615, queue 18446744073709551615, age 0.0 s, stalls 0"),
            (2, "bleFlow", "tx 18446744073709551615, rx 0, queue 0, age 0.0 s, stalls 0"),
        ])
        let side = TraceAnalysis.bleFlow(of: TraceAnalysis.parse(jsonLines: lines), side: .client)
        XCTAssertEqual(side.bytesSent, UInt64.max, "sums saturate")
        XCTAssertEqual(side.samples, 4)
        XCTAssertTrue(side.runs.allSatisfy { $0.sustainedSendRate == nil || $0.sustainedSendRate!.isFinite })
        let empty = TraceAnalysis.bleFlow(of: TraceAnalysis.parse(jsonLines: ""), side: .client)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.runs, [])
    }
}
