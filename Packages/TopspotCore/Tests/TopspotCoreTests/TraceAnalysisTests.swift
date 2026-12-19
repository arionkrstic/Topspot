import Foundation
import XCTest
import TopspotCore

private func traceLine(_ t: Double, _ kind: String, _ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try! encoder.encode(TraceEntry(t: t, kind: kind, value: value))
    return String(decoding: data, as: UTF8.self)
}

private func traceLines(_ items: [(Double, String, String)]) -> String {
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
}
