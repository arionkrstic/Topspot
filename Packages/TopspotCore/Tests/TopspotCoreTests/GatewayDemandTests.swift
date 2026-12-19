import Foundation
import XCTest
import TopspotCore

/// The gateway-demand control message, the control features that gate it, and the
/// `GatewayDemand` helper the iPhone runs once a second (D16). Fake clock throughout.
final class GatewayDemandTests: XCTestCase {

    // MARK: - Wire format

    private func control(_ json: String) -> Data { Data([1]) + Data(json.utf8) }

    private func reportJSON(v: String = "1", q: String = "65536", age: String = "250", down: String = "123456789",
                            span: String = "1000") -> String {
        #"{"gatewayDemand":{"_0":{"v":\#(v),"q":\#(q),"age":\#(age),"down":\#(down),"span":\#(span)}}}"#
    }

    func testNewMessagesRoundTripThroughTheControlCodec() throws {
        let report = GatewayDemandReport(queuedBytes: 65_536, oldestQueuedAgeMilliseconds: 250,
                                         bytesFromInternet: 123_456_789, spanMilliseconds: 1_000)
        let messages: [ControlMessage] = [
            .gatewayDemand(report),
            .gatewayDemand(GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 0,
                                               bytesFromInternet: GatewayDemandReport.maximumCounter, spanMilliseconds: 0)),
            .ping(ControlPing(id: 1)),
            .pong(ControlPing(id: .max)),
            .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi])),
            .capabilities(CapabilityAdvert(dataTransports: [.usb], features: [])),
        ]
        for message in messages {
            XCTAssertEqual(try ControlCodec.decode(ControlCodec.encode(message)), message, "\(message)")
        }
        XCTAssertEqual(try ControlCodec.decode(control(reportJSON())), .gatewayDemand(report),
                       "the hand-written layout below is the real one")
        XCTAssertEqual(report.oldestQueuedAge, 0.25, accuracy: 1e-12)
        XCTAssertEqual(report.span, 1, accuracy: 1e-12)
        XCTAssertLessThan(try ControlCodec.encode(.gatewayDemand(report)).count, 100, "small enough to send each second")
    }

    func testAdvertsStayCompatibleWithOlderPeers() throws {
        XCTAssertEqual(CapabilityAdvert(dataTransports: []).features, .supported, "this build advertises what it supports")

        // An advert without features encodes exactly as the version 1 advert did.
        let plain = try ControlCodec.encode(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth], features: [])))
        XCTAssertEqual(String(decoding: plain.dropFirst(), as: UTF8.self),
                       #"{"capabilities":{"_0":{"dataTransports":["bluetooth"],"protocolVersion":1}}}"#)

        // An older peer's advert has no features key: it supports none of the additions.
        let old = try ControlCodec.decode(control(#"{"capabilities":{"_0":{"dataTransports":["peerWiFi"],"protocolVersion":1}}}"#))
        XCTAssertEqual(old, .capabilities(CapabilityAdvert(dataTransports: [.peerWiFi], features: [])))

        // Bits from a newer peer are carried and ignored.
        let newer = try ControlCodec.decode(control(
            #"{"capabilities":{"_0":{"dataTransports":[],"features":2147483651,"protocolVersion":1}}}"#))
        guard case .capabilities(let advert) = newer else { return XCTFail("not an advert") }
        XCTAssertTrue(advert.features.contains(.gatewayDemand))
        XCTAssertTrue(advert.features.contains(.controlPing))
        XCTAssertEqual(advert.features.subtracting(.supported).rawValue, 1 << 31)

        XCTAssertThrowsError(try ControlCodec.decode(control(
            #"{"capabilities":{"_0":{"dataTransports":[],"features":-1,"protocolVersion":1}}}"#))) {
            XCTAssertEqual($0 as? ControlCodecError, .malformed)
        }
    }

    func testDecoderRejectsMalformedOrOutOfRangeReports() {
        let bad: [(String, String)] = [
            ("another layout version", reportJSON(v: "2")),
            ("version zero", reportJSON(v: "0")),
            ("queue beyond 1 GiB", reportJSON(q: "1073741825")),
            ("age beyond an hour", reportJSON(age: "3600001")),
            ("an age with nothing queued", reportJSON(q: "0", age: "5")),
            ("a counter past 2^53 - 1", reportJSON(down: "9007199254740992")),
            ("a span beyond a minute", reportJSON(span: "60001")),
            ("a negative queue", reportJSON(q: "-1")),
            ("a fractional counter", reportJSON(down: "1.5")),
            ("a string", reportJSON(span: #""1000""#)),
            ("a missing field", #"{"gatewayDemand":{"_0":{"v":1,"q":0,"age":0,"down":0}}}"#),
            ("a ping without an identifier", #"{"ping":{"_0":{}}}"#),
            ("a pong with a negative identifier", #"{"pong":{"_0":{"id":-3}}}"#),
        ]
        for (label, json) in bad {
            XCTAssertThrowsError(try ControlCodec.decode(control(json)), label) {
                XCTAssertEqual($0 as? ControlCodecError, .malformed, label)
            }
        }
        // The limits themselves are accepted.
        XCTAssertNoThrow(try ControlCodec.decode(control(reportJSON(q: "1073741824", age: "3600000",
                                                                    down: "9007199254740991", span: "60000"))))
    }

    func testInitializerClampsIntoTheWireRange() throws {
        let report = GatewayDemandReport(queuedBytes: .max, oldestQueuedAgeMilliseconds: .max,
                                         bytesFromInternet: .max, spanMilliseconds: 70_000)
        XCTAssertEqual(report.queuedBytes, GatewayDemandReport.maximumQueuedBytes)
        XCTAssertEqual(report.oldestQueuedAgeMilliseconds, GatewayDemandReport.maximumAgeMilliseconds)
        XCTAssertEqual(report.bytesFromInternet, GatewayDemandReport.maximumCounter)
        XCTAssertEqual(report.spanMilliseconds, 0, "a span too long to trust says nothing")
        XCTAssertEqual(GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 40, bytesFromInternet: 0,
                                           spanMilliseconds: 0).oldestQueuedAgeMilliseconds, 0)
        XCTAssertEqual(try ControlCodec.decode(ControlCodec.encode(.gatewayDemand(report))), .gatewayDemand(report))
    }

    // MARK: - GatewayDemand helper

    private func reading(_ time: TimeInterval, _ internet: UInt64, queued: Int = 0,
                         age: TimeInterval = 0) -> GatewayDemandReading {
        GatewayDemandReading(time: time, bytesFromInternet: internet, queuedBytes: queued, oldestQueuedAge: age)
    }

    func testFirstReadingIsTheBaselineAndAnIdleGatewayStaysSilent() throws {
        var demand = GatewayDemand()
        let first = try XCTUnwrap(demand.next(reading(0, 7_000)))
        XCTAssertEqual(first, GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 0,
                                                  bytesFromInternet: 7_000, spanMilliseconds: 0))
        for second in 1...30 {
            XCTAssertNil(demand.next(reading(Double(second), 7_000)), "t=\(second)")
        }
        XCTAssertEqual(demand.reportsProduced, 1)
    }

    func testARunningDownloadIsReportedEverySecondAndOnceMoreWhenItStops() throws {
        var demand = GatewayDemand()
        _ = demand.next(reading(0, 0))
        for second in 1...3 {
            let report = try XCTUnwrap(demand.next(reading(Double(second), UInt64(second) * 50_000)))
            XCTAssertEqual(report.bytesFromInternet, UInt64(second) * 50_000)
            XCTAssertEqual(report.spanMilliseconds, 1_000)
        }
        let stopped = try XCTUnwrap(demand.next(reading(4, 150_000)), "the client must see the rate fall to zero")
        XCTAssertEqual(stopped.bytesFromInternet, 150_000)
        XCTAssertEqual(stopped.spanMilliseconds, 1_000, "nothing arrived over this span")
        XCTAssertNil(demand.next(reading(5, 150_000)))
        XCTAssertNil(demand.next(reading(9, 150_000)))
    }

    func testBytesAfterAQuietPeriodAreNotAveragedOverIt() throws {
        var demand = GatewayDemand()
        _ = demand.next(reading(0, 0))
        for second in 1...9 { XCTAssertNil(demand.next(reading(Double(second), 0))) }
        let report = try XCTUnwrap(demand.next(reading(10, 40_000)))
        XCTAssertEqual(report.spanMilliseconds, 1_000, "the bytes arrived after the reading at 9")
    }

    func testAtMostOneReportPerSecondLessTimerSlack() throws {
        var demand = GatewayDemand()
        _ = try XCTUnwrap(demand.next(reading(0, 0)))
        XCTAssertNil(demand.next(reading(0.5, 10_000)), "too soon")
        let early = try XCTUnwrap(demand.next(reading(0.96, 30_000)), "a timer 40 ms early still reports")
        XCTAssertEqual(early.bytesFromInternet, 30_000)
        XCTAssertEqual(early.spanMilliseconds, 960, "the held-back bytes are in this report's span")
        XCTAssertNil(demand.next(reading(1.5, 40_000)))
        XCTAssertNil(demand.next(reading(1.9, 50_000)), "60 ms early is too early")
        XCTAssertNotNil(demand.next(reading(2.0, 60_000)))
        XCTAssertEqual(demand.reportsProduced, 3)
    }

    func testQueueChangesAndHeartbeats() throws {
        var demand = GatewayDemand()
        var sentAt: [TimeInterval] = []
        for tenth in 0...120 {
            let t = Double(tenth) / 10
            // A stuck queue whose age the gateway reports unchanged.
            if demand.next(reading(t, 0, queued: 1_000, age: 0.5)) != nil { sentAt.append(t) }
        }
        XCTAssertEqual(sentAt, [0, 5, 10], "repeated every 5 s while non-empty, even unchanged")

        var growing = GatewayDemand()
        var ages: [UInt32] = []
        for second in 0...3 {
            if let report = growing.next(reading(Double(second), 0, queued: 2_000, age: Double(second) + 0.25)) {
                ages.append(report.oldestQueuedAgeMilliseconds)
            }
        }
        XCTAssertEqual(ages, [250, 1_250, 2_250, 3_250], "a waiting queue ages, so it is reported each second")
        let drained = try XCTUnwrap(growing.next(reading(4, 0, queued: 0, age: 9)))
        XCTAssertEqual(drained.queuedBytes, 0)
        XCTAssertEqual(drained.oldestQueuedAgeMilliseconds, 0, "no age without a queue")
        XCTAssertNil(growing.next(reading(9, 0)), "empty and idle: no heartbeat")
    }

    func testGapsRestartsAndABackwardClockGiveNoSpan() throws {
        var demand = GatewayDemand()
        _ = demand.next(reading(0, 0))
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(1, 1_000))).spanMilliseconds, 1_000)
        // Suspended for 9 s: when the 4 000 bytes arrived is unknown.
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(10, 5_000))).spanMilliseconds, 0)
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(11, 6_000))).spanMilliseconds, 1_000)
        // The counter restarted (a new data plane): a new series.
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(12, 10))).spanMilliseconds, 0)
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(13, 1_010))).spanMilliseconds, 1_000)
        // The clock went backwards: report at once, with no span.
        let back = try XCTUnwrap(demand.next(reading(5, 2_000)))
        XCTAssertEqual(back.spanMilliseconds, 0)
        XCTAssertNil(demand.next(reading(.nan, 9_000)), "non-finite times are ignored")
        XCTAssertEqual(try XCTUnwrap(demand.next(reading(6, 3_000))).spanMilliseconds, 1_000)
    }

    func testResetStartsANewSeriesAndInputsAreSanitized() throws {
        var demand = GatewayDemand()
        _ = demand.next(reading(0, 0))
        _ = demand.next(reading(1, 5_000))
        demand.reset()
        let fresh = try XCTUnwrap(demand.next(reading(1.2, 6_000)), "a new series reports at once")
        XCTAssertEqual(fresh.spanMilliseconds, 0)

        var odd = GatewayDemand()
        let report = try XCTUnwrap(odd.next(reading(0, .max, queued: -5, age: .nan)))
        XCTAssertEqual(report.queuedBytes, 0)
        XCTAssertEqual(report.oldestQueuedAgeMilliseconds, 0)
        XCTAssertEqual(report.bytesFromInternet, GatewayDemandReport.maximumCounter)
        let huge = try XCTUnwrap(odd.next(reading(1, .max, queued: .max, age: .infinity)))
        XCTAssertEqual(huge.queuedBytes, GatewayDemandReport.maximumQueuedBytes)
        XCTAssertEqual(huge.oldestQueuedAgeMilliseconds, 0, "a non-finite age is unknown, not huge")
        XCTAssertNoThrow(try ControlCodec.decode(ControlCodec.encode(.gatewayDemand(huge))))
    }
}
