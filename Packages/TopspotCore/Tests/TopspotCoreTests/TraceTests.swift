import Foundation
import XCTest
import TopspotCore

final class TraceTests: XCTestCase {
    func testTimesAreRelativeAndBufferIsBounded() {
        var trace = TraceRecorder(capacity: 3, origin: 1_000)
        trace.record(.bluetooth(.poweredOn), now: 1_000.5)
        trace.record(.cellular(true), now: 1_001)
        trace.record(.dataLinkReady(.peerWiFi), now: 1_002.25)
        trace.record(.decision(accepted: true), now: 1_003)
        XCTAssertEqual(trace.all.map(\.t), [1, 2.25, 3])
        XCTAssertEqual(trace.dropped, 1)
    }

    func testRecoveryDurationDerivedFromStatus() {
        var trace = TraceRecorder(origin: 0)
        trace.record(status: .online(.peerWiFi), now: 1)
        trace.record(status: .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 1), now: 10)
        trace.record(status: .controlRecovering(dataStillFlowing: .peerWiFi, attempt: 2), now: 12)
        trace.record(status: .online(.peerWiFi), now: 14.5)
        XCTAssertEqual(trace.all.last, TraceEntry(t: 14.5, kind: "controlRecovered", value: "4.5 s"))
    }

    func testFreeTextNeverReachesTheTrace() {
        var trace = TraceRecorder(origin: 0)
        trace.record(.lifecycle("connected to example.com via 10.0.0.1"), now: 1)
        trace.record(.status(.offline(.peerRejectedMode("user@example.com"))), now: 2)
        let export = trace.exportJSONLines()
        XCTAssertFalse(export.contains("example.com"))
        XCTAssertFalse(export.contains("10.0.0.1"))
        XCTAssertTrue(export.contains(#""value":"other""#))
        XCTAssertEqual(export.split(separator: "\n").count, 2)
    }

    // MARK: T1.4 flow, credit and path events

    func testPathAcceptedAndCreditModeAreFixedNames() {
        var trace = TraceRecorder(origin: 0)
        trace.record(.pathAccepted(.peerToPeer, for: .peerWiFi), now: 1)
        trace.record(.pathAccepted(.usb, for: .usb), now: 2)
        trace.record(.creditMode(.awaitingAuthentication), now: 3)
        trace.record(.creditMode(.sealed), now: 4)
        trace.record(.creditMode(.plaintext), now: 5)
        XCTAssertEqual(trace.all, [
            TraceEntry(t: 1, kind: "pathAccepted", value: "peerToPeer for peerWiFi"),
            TraceEntry(t: 2, kind: "pathAccepted", value: "usb for usb"),
            TraceEntry(t: 3, kind: "creditMode", value: "awaiting"),
            TraceEntry(t: 4, kind: "creditMode", value: "sealed"),
            TraceEntry(t: 5, kind: "creditMode", value: "plaintext"),
        ])
    }

    func testRevocationAndProbeMarkersAreLifecycleNames() {
        var trace = TraceRecorder(origin: 0)
        let names = ["pairingRevoked", "probeControlReplay", "probeDataReplay", "probePlaintextGrant",
                     "peerDirectDial", "peerBrowseDial",
                     "peerAttempt-handshakeFailed", "peerAttempt-wrongPath",
                     "peerAttempt-unverifiedPath", "peerAttempt-connectionFailed", "peerAttempt-timedOut",
                     "peerSearch-discoveryUnavailable", "peerSearch-deadline", "peerSearch-attempts"]
        for (index, name) in names.enumerated() { trace.record(.lifecycle(name), now: Double(index)) }
        XCTAssertEqual(trace.all.map(\.value), names)
        XCTAssertTrue(trace.all.allSatisfy { $0.kind == "lifecycle" })
        XCTAssertEqual(TraceReport.screen(jsonLines: trace.exportJSONLines()).rejectedCount, 0)
    }

    func testBLEFlowWritesTwoEntriesAtOneTime() {
        var trace = TraceRecorder(origin: 100)
        let sample = BLEFlowSample(dataBytesSent: 4096, dataBytesReceived: 12, queuedDataBytes: 2048,
                                   oldestQueuedAge: 0.12345, creditStalls: 3, isCreditStalled: true,
                                   grantsSent: 1, grantsReceived: 2, controlBytesSent: 64, controlBytesReceived: 28)
        trace.record(.bleFlow(sample), now: 101.5)
        trace.record(.bleFlow(BLEFlowSample()), now: 102)
        XCTAssertEqual(trace.all, [
            TraceEntry(t: 1.5, kind: "bleFlow", value: "tx 4096, rx 12, queue 2048, age 0.123 s, stalls 3, stalled"),
            TraceEntry(t: 1.5, kind: "bleGrants", value: "grants tx/rx 1/2, control bytes tx/rx 64/28"),
            TraceEntry(t: 2, kind: "bleFlow", value: "tx 0, rx 0, queue 0, age 0.0 s, stalls 0"),
            TraceEntry(t: 2, kind: "bleGrants", value: "grants tx/rx 0/0, control bytes tx/rx 0/0"),
        ])
    }

    func testBLEFlowValuesAreCappedAndCleaned() {
        var trace = TraceRecorder(origin: 0)
        trace.record(.bleFlow(BLEFlowSample(dataBytesSent: .max, dataBytesReceived: .max, queuedDataBytes: .max,
                                            oldestQueuedAge: 1e300, creditStalls: .max, isCreditStalled: true,
                                            grantsSent: .max, grantsReceived: .max,
                                            controlBytesSent: .max, controlBytesReceived: .max)), now: 1)
        trace.record(.bleFlow(BLEFlowSample(queuedDataBytes: -1, oldestQueuedAge: .nan, creditStalls: -7,
                                            grantsSent: -1, grantsReceived: .min)), now: 2)
        trace.record(.bleFlow(BLEFlowSample(oldestQueuedAge: -Double.infinity)), now: 3)
        let values = trace.all.map(\.value)
        XCTAssertEqual(values[0], "tx 999999999999, rx 999999999999, queue 999999999, age 99999.999 s, stalls 999999999, stalled")
        XCTAssertEqual(values[1], "grants tx/rx 999999999/999999999, control bytes tx/rx 999999999999/999999999999")
        XCTAssertEqual(values[2], "tx 0, rx 0, queue 0, age 0.0 s, stalls 0")
        XCTAssertEqual(values[3], "grants tx/rx 0/0, control bytes tx/rx 0/0")
        XCTAssertEqual(values[4], "tx 0, rx 0, queue 0, age 0.0 s, stalls 0")
        XCTAssertTrue(values.allSatisfy { $0.count <= 96 }, "every value fits the report's screen")
    }

    func testBLEFlowEventsCountTowardsCapacity() {
        var trace = TraceRecorder(capacity: 3, origin: 0)
        XCTAssertEqual(trace.count, 0)
        trace.record(.cellular(true), now: 1)
        XCTAssertEqual(trace.count, 1)
        trace.record(.bleFlow(BLEFlowSample(dataBytesSent: 1)), now: 2)
        XCTAssertEqual(trace.count, 3, "a flow sample takes two entries")
        trace.record(.bleFlow(BLEFlowSample(dataBytesSent: 2)), now: 3)
        XCTAssertEqual(trace.count, 3, "the ring wrapped, but the retained count did not grow")
        XCTAssertEqual(trace.all.map(\.kind), ["bleGrants", "bleFlow", "bleGrants"])
        XCTAssertEqual(trace.dropped, 2)
    }

    func testFlowGateRecordsChangesAtTheCallersRate() {
        var gate = BLEFlowTraceGate(interval: 5)
        let idle = BLEFlowSample()
        XCTAssertTrue(gate.shouldRecord(idle, now: 0), "first sample")
        XCTAssertFalse(gate.shouldRecord(idle, now: 4), "unchanged, within the interval")
        XCTAssertTrue(gate.shouldRecord(idle, now: 5), "one unchanged sample closes the burst")
        XCTAssertFalse(gate.shouldRecord(idle, now: 100), "then nothing while idle, however late")

        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 1000), now: 101), "changed after the interval")
        XCTAssertFalse(gate.shouldRecord(BLEFlowSample(dataBytesSent: 2000), now: 103), "changed within the interval")
        XCTAssertFalse(gate.shouldRecord(BLEFlowSample(dataBytesSent: 3000), now: 105.9))
        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 4000), now: 106), "interval reached")
        XCTAssertFalse(gate.shouldRecord(BLEFlowSample(dataBytesSent: 4000), now: 108))
        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 4000), now: 111), "closing sample")
        XCTAssertFalse(gate.shouldRecord(BLEFlowSample(dataBytesSent: 4000), now: 120))

        // A counter going down is a reset: recorded at once.
        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 10), now: 121))
        // A clock that went backwards records rather than waiting.
        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 20), now: 50))

        gate.reset()
        XCTAssertTrue(gate.shouldRecord(BLEFlowSample(dataBytesSent: 20), now: 51), "first after reset")
    }

    func testFlowGateIntervalIsClamped() {
        XCTAssertEqual(BLEFlowTraceGate(interval: 0).interval, 1)
        XCTAssertEqual(BLEFlowTraceGate(interval: -3).interval, 1)
        XCTAssertEqual(BLEFlowTraceGate(interval: 1e9).interval, 3600)
        XCTAssertEqual(BLEFlowTraceGate(interval: .nan).interval, 10)
        XCTAssertEqual(BLEFlowTraceGate(interval: 2).interval, 2)
    }

    func testSampleFromEndpointMetrics() throws {
        var endpoint = BLEFlowEndpoint(maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertTrue(try endpoint.enqueueData(Data(repeating: 1, count: 100), now: 0))
        _ = endpoint.nextFragment()   // the initial grant; no credit for data yet
        _ = endpoint.nextFragment()
        let metrics = endpoint.metrics(now: 3)
        let sample = BLEFlowSample(metrics)
        XCTAssertEqual(sample.queuedDataBytes, metrics.queuedDataBytes)
        XCTAssertEqual(sample.oldestQueuedAge, metrics.oldestQueuedAge)
        XCTAssertEqual(sample.creditStalls, metrics.creditStalls)
        XCTAssertEqual(sample.isCreditStalled, metrics.isCreditStalled)
        XCTAssertEqual(sample.grantsSent, metrics.grantsSent)
        XCTAssertEqual(sample.controlBytesSent, metrics.controlBytesSent)
        XCTAssertEqual(sample.dataBytesSent, 0)
        XCTAssertEqual(sample.queuedDataBytes, 100)
        XCTAssertEqual(sample.oldestQueuedAge, 3)
        XCTAssertEqual(sample.grantsSent, 1)
        XCTAssertTrue(sample.isCreditStalled)
    }
}
