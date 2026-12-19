import Foundation
import XCTest
import TopspotCore

/// Credit mechanics (windows, stalls, backpressure, cancellation, failure) in plaintext credit
/// mode, which older peers still use and whose bookkeeping sealed mode shares. Sealed credit,
/// negotiation and the attacks they close are in `BLEFlowAuthTests`.
final class BLEFlowTests: XCTestCase {

    private func payload(_ count: Int, seed: UInt8 = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7 &+ Int(seed) &* 13) })
    }

    /// Writes every fragment `from` will offer into `to`, as a link that always has room.
    private func drain(_ from: inout BLEFlowEndpoint, into to: inout BLEFlowEndpoint,
                       now: TimeInterval) throws -> [BLEFlowInbound] {
        var results: [BLEFlowInbound] = []
        var moved = 0
        while let fragment = from.nextFragment() {
            moved += 1
            guard moved < 100_000 else {
                XCTFail("drain did not finish")
                break
            }
            if let result = try to.receive(fragment, now: now) { results.append(result) }
        }
        return results
    }

    private let small = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 200, sendBufferLimit: 1_000)

    /// A sender holding three 100-byte messages against a 200-byte window the receiver
    /// never reads: two are delivered, the third waits for credit.
    private func stalledPair() throws -> (sender: BLEFlowEndpoint, receiver: BLEFlowEndpoint) {
        var sender = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        for seed in 0..<3 { XCTAssertTrue(try sender.enqueueData(payload(100, seed: UInt8(seed)), now: 0)) }

        // No grant has reached the sender yet: only its own grant to the receiver moves.
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 1), [.creditGranted])
        var metrics = sender.metrics(now: 1)
        XCTAssertEqual(metrics.dataBytesSent, 0)
        XCTAssertEqual(metrics.availableCredit, 0)
        XCTAssertEqual(metrics.creditStalls, 1)
        XCTAssertTrue(metrics.isCreditStalled)
        XCTAssertEqual(metrics.queuedDataBytes, 300)

        XCTAssertEqual(try drain(&receiver, into: &sender, now: 2), [.creditGranted])
        XCTAssertEqual(sender.metrics(now: 2).availableCredit, 200)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 3), [.dataAvailable, .dataAvailable])
        metrics = sender.metrics(now: 3)
        XCTAssertEqual(metrics.dataBytesSent, 200)
        XCTAssertEqual(metrics.availableCredit, 0)
        XCTAssertEqual(metrics.creditStalls, 2)
        XCTAssertEqual(metrics.queuedDataBytes, 100)
        XCTAssertEqual(receiver.metrics(now: 3).unreadDataBytes, 200)
        XCTAssertEqual(receiver.metrics(now: 3).dataBytesReceived, 200)
        return (sender, receiver)
    }

    func testCreditExhaustionBlocksDataButNeverControl() throws {
        var (sender, receiver) = try stalledPair()
        XCTAssertTrue(try sender.sendControl(Data("mode".utf8)))
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 4), [.control(Data("mode".utf8))])
        XCTAssertEqual(sender.metrics(now: 4).dataBytesSent, 200, "control moved, data did not")
        XCTAssertNil(sender.nextFragment())
        XCTAssertGreaterThan(sender.metrics(now: 4).controlBytesSent, 0)
        XCTAssertEqual(receiver.metrics(now: 4).controlBytesReceived, sender.metrics(now: 4).controlBytesSent)
    }

    func testControlOvertakesADataMessageInFlight() throws {
        var sender = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        _ = try drain(&receiver, into: &sender, now: 0)
        _ = try drain(&sender, into: &receiver, now: 0)
        try sender.enqueueData(payload(100), now: 0)
        let first = try XCTUnwrap(sender.nextFragment())
        XCTAssertEqual(first[first.startIndex] & 0x3F, BLEChannel.data.rawValue)
        XCTAssertNil(try receiver.receive(first, now: 0))
        try sender.sendControl(Data([7]))
        let next = try XCTUnwrap(sender.nextFragment())
        XCTAssertEqual(next[next.startIndex] & 0x3F, BLEChannel.control.rawValue)
        XCTAssertEqual(try receiver.receive(next, now: 0), .control(Data([7])))
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 0), [.dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(100))
    }

    func testReadsReturnCreditAndResumeFlow() throws {
        var (sender, receiver) = try stalledPair()
        XCTAssertEqual(receiver.readData(), payload(100, seed: 0))
        XCTAssertEqual(try drain(&receiver, into: &sender, now: 4), [.creditGranted])
        XCTAssertEqual(sender.metrics(now: 4).availableCredit, 100)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 5), [.dataAvailable])

        let metrics = sender.metrics(now: 5)
        XCTAssertEqual(metrics.dataBytesSent, 300)
        XCTAssertEqual(metrics.queuedDataBytes, 0)
        XCTAssertEqual(metrics.oldestQueuedAge, 0)
        XCTAssertFalse(metrics.isCreditStalled)
        XCTAssertEqual(metrics.grantsReceived, 2)
        XCTAssertEqual(receiver.readData(), payload(100, seed: 1))
        XCTAssertEqual(receiver.readData(), payload(100, seed: 2))
        XCTAssertNil(receiver.readData())
        XCTAssertEqual(receiver.metrics(now: 5).unreadDataBytes, 0)
    }

    func testRepeatedOrStaleGrantIsIgnored() throws {
        var sender = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        let grant = { (limit: UInt64) in
            try BLEFragmenter.fragments(of: BLECreditGrant(limit: limit).encoded(), channel: .control,
                                        messageID: 0, maximumWriteLength: 20)[0]
        }
        XCTAssertEqual(try sender.receive(grant(500), now: 0), .creditGranted)
        XCTAssertNil(try sender.receive(grant(500), now: 0))
        XCTAssertNil(try sender.receive(grant(300), now: 0))
        XCTAssertEqual(sender.metrics(now: 0).availableCredit, 500)
        XCTAssertEqual(sender.metrics(now: 0).grantsReceived, 1)
    }

    func testSlowReaderProducesBackpressureWithBoundedMemory() throws {
        let config = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 200, sendBufferLimit: 300)
        var sender = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        _ = try drain(&receiver, into: &sender, now: 0)

        var accepted: [Data] = []
        var refused = 0
        for round in 0..<50 {
            let now = TimeInterval(round)
            let message = payload(100, seed: UInt8(round))
            if try sender.enqueueData(message, now: now) { accepted.append(message) } else { refused += 1 }
            _ = try drain(&sender, into: &receiver, now: now)
            XCTAssertLessThanOrEqual(receiver.metrics(now: now).unreadDataBytes, 200)
            XCTAssertLessThanOrEqual(sender.metrics(now: now).queuedDataBytes, 300)
        }
        // Window (200) plus send buffer (300), then refusal.
        XCTAssertEqual(accepted.count, 5)
        XCTAssertEqual(refused, 45)
        XCTAssertEqual(sender.freeSendBufferBytes, 0)
        let metrics = sender.metrics(now: 49)
        XCTAssertEqual(metrics.dataBytesSent, 200)
        XCTAssertEqual(metrics.queuedDataBytes, 300)
        XCTAssertEqual(metrics.oldestQueuedAge, 47, "oldest waiting message was queued in round 2")
        XCTAssertEqual(metrics.creditStalls, 1)
        XCTAssertEqual(receiver.metrics(now: 49).unreadDataBytes, 200)
        XCTAssertFalse(try sender.enqueueDataStream(payload(1), now: 49))

        // The reader catches up and everything accepted arrives, in order.
        var delivered: [Data] = []
        for step in 0..<20 where delivered.count < accepted.count {
            while let message = receiver.readData() { delivered.append(message) }
            _ = try drain(&receiver, into: &sender, now: 50 + TimeInterval(step))
            _ = try drain(&sender, into: &receiver, now: 50 + TimeInterval(step))
        }
        XCTAssertEqual(delivered, accepted)
        XCTAssertEqual(sender.metrics(now: 70).queuedDataBytes, 0)
    }

    func testCancellationDropsUnsentDataAndFinishesTheMessageInFlight() throws {
        let config = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 1_000, sendBufferLimit: 1_000)
        var sender = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        _ = try drain(&receiver, into: &sender, now: 0)
        _ = try drain(&sender, into: &receiver, now: 0)
        for seed in 0..<3 { try sender.enqueueData(payload(100, seed: UInt8(seed)), now: 1) }

        for _ in 0..<2 { XCTAssertNil(try receiver.receive(try XCTUnwrap(sender.nextFragment()), now: 2)) }
        XCTAssertEqual(sender.cancelPendingData(), 200)
        XCTAssertGreaterThan(sender.metrics(now: 2).queuedDataBytes, 0, "the started message is still queued")

        XCTAssertEqual(try drain(&sender, into: &receiver, now: 3), [.dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(100, seed: 0))
        XCTAssertNil(receiver.readData())
        var metrics = sender.metrics(now: 3)
        XCTAssertEqual(metrics.queuedDataBytes, 0)
        XCTAssertEqual(metrics.oldestQueuedAge, 0)
        XCTAssertEqual(metrics.dataBytesSent, 100)
        XCTAssertEqual(metrics.availableCredit, 900, "cancelled data never consumed credit")

        try sender.enqueueData(payload(50, seed: 9), now: 4)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 4), [.dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(50, seed: 9))
        metrics = sender.metrics(now: 4)
        XCTAssertEqual(metrics.dataBytesSent, 150)
    }

    func testResetClearsEverythingIncludingFailure() throws {
        var (sender, receiver) = try stalledPair()
        // A data message the receiver never granted credit for.
        let rogue = try BLEFragmenter.fragments(of: payload(10), channel: .data, messageID: 0, maximumWriteLength: 20)[0]
        XCTAssertThrowsError(try receiver.receive(rogue, now: 4)) {
            XCTAssertEqual($0 as? BLEFlowError, .creditExceeded(received: 210, limit: 200))
        }
        XCTAssertEqual(receiver.failure, .creditExceeded(received: 210, limit: 200))
        XCTAssertThrowsError(try receiver.receive(rogue, now: 4))
        XCTAssertThrowsError(try receiver.enqueueData(payload(1), now: 4))
        XCTAssertEqual(receiver.freeSendBufferBytes, 0)
        XCTAssertTrue(try receiver.sendControl(Data("goodbye".utf8)), "control still works after a failure")

        sender.reset()
        receiver.reset()
        XCTAssertNil(receiver.failure)
        for endpoint in [sender, receiver] {
            let metrics = endpoint.metrics(now: 5)
            XCTAssertEqual(metrics.queuedDataBytes, 0)
            XCTAssertEqual(metrics.dataBytesSent, 0)
            XCTAssertEqual(metrics.dataBytesReceived, 0)
            XCTAssertEqual(metrics.controlBytesSent, 0)
            XCTAssertEqual(metrics.creditStalls, 0)
            XCTAssertEqual(metrics.availableCredit, 0)
            XCTAssertEqual(metrics.unreadDataBytes, 0)
        }
        XCTAssertNil(receiver.readData())
        // The first fragment after a reset is the initial grant; the pair works again.
        XCTAssertTrue(try sender.enqueueData(payload(60), now: 5))
        XCTAssertEqual(try drain(&receiver, into: &sender, now: 5), [.creditGranted])
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 5), [.creditGranted, .dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(60))
    }

    func testCreditMessageCodec() throws {
        let grant = BLECreditGrant(limit: 0x0102_0304_0506_0708)
        XCTAssertEqual([UInt8](grant.encoded()), [0xC7, 0x01, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(try BLECreditGrant.decode(grant.encoded()), grant)
        XCTAssertEqual(try BLECreditGrant.decode(BLECreditGrant(limit: .max).encoded()).limit, .max)
    }

    func testMalformedAndOversizedControlMessagesAreRejected() throws {
        let cases: [(Data, BLEFlowError)] = [
            (Data([0xC7, 0x01, 0, 0, 0, 0, 0, 0, 1]), .malformedCreditMessage),
            (Data([0xC7, 0x01, 0, 0, 0, 0, 0, 0, 0, 1, 0]), .creditMessageTooLarge(11)),
            (Data([0xC7]) + Data(repeating: 0xFF, count: 2_999), .creditMessageTooLarge(3_000)),
            (Data([0xC7, 0x02, 0, 0, 0, 0, 0, 0, 0, 1]), .unsupportedCreditVersion(2)),
            (Data([0x55, 1, 2]), .unknownControlKind(0x55)),
            (Data(), .emptyControlEnvelope),
            // Over the reassembly bound: refused from the declared length, before buffering.
            (Data([0x00]) + Data(repeating: 1, count: 4_097), .framing(.messageTooLarge(4_098))),
        ]
        for (message, expected) in cases {
            var endpoint = BLEFlowEndpoint(configuration: small, maximumWriteLength: 185, creditMode: .plaintext)
            let fragments = try BLEFragmenter.fragments(of: message, channel: .control, messageID: 0, maximumWriteLength: 185)
            var thrown: Error?
            for fragment in fragments {
                do { _ = try endpoint.receive(fragment, now: 0) } catch { thrown = error; break }
            }
            XCTAssertEqual(thrown as? BLEFlowError, expected, "\([UInt8](message.prefix(3)))")
            XCTAssertEqual(endpoint.failure, expected)
            XCTAssertEqual(endpoint.metrics(now: 0).availableCredit, 0, "no credit from a rejected grant")
        }
    }

    func testDataViolationsAreRejected() throws {
        // Larger than this end accepts, though within the reassembly bound.
        var receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 185, creditMode: .plaintext)
        _ = receiver.nextFragment()  // stages a 200-byte grant
        let big = try BLEFragmenter.fragments(of: payload(150), channel: .data, messageID: 0, maximumWriteLength: 185)
        XCTAssertThrowsError(try receiver.receive(big[0], now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .dataMessageTooLarge(150))
        }

        // An empty data message would cost no credit, so it is refused.
        receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 185, creditMode: .plaintext)
        _ = receiver.nextFragment()
        let empty = try BLEFragmenter.fragments(of: Data(), channel: .data, messageID: 0, maximumWriteLength: 185)[0]
        XCTAssertThrowsError(try receiver.receive(empty, now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .emptyDataMessage)
        }

        // A partial data message that ages out loses bytes the sender counted.
        receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        _ = receiver.nextFragment()
        let parts = try BLEFragmenter.fragments(of: payload(50), channel: .data, messageID: 0, maximumWriteLength: 20)
        XCTAssertNil(try receiver.receive(parts[0], now: 0))
        XCTAssertThrowsError(try receiver.receive(parts[1], now: 10.5)) {
            XCTAssertEqual($0 as? BLEFlowError, .partialDataExpired)
        }

        // Framing violations fail the flow too.
        receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertThrowsError(try receiver.receive(parts[1], now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .framing(.continuationWithoutStart(.data)))
        }
        XCTAssertNotNil(receiver.failure)
    }

    func testLocalSizeLimits() throws {
        var endpoint = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertThrowsError(try endpoint.enqueueData(Data(), now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .emptyDataMessage)
        }
        XCTAssertThrowsError(try endpoint.enqueueData(payload(101), now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .dataMessageTooLarge(101))
        }
        XCTAssertThrowsError(try endpoint.sendControl(payload(4_097))) {
            XCTAssertEqual($0 as? BLEFlowError, .controlMessageTooLarge(4_097))
        }
        let clamped = BLEFlowConfiguration(maximumDataMessageLength: 500, receiveWindow: 10, sendBufferLimit: 10,
                                           controlQueueLimit: 1)
        XCTAssertEqual(clamped.receiveWindow, 500)
        XCTAssertEqual(clamped.sendBufferLimit, 500)
        XCTAssertGreaterThan(clamped.controlQueueLimit, 4_096)
    }

    func testPeekAllowsARefusedWriteToBeRetried() throws {
        var endpoint = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        let grant = try XCTUnwrap(endpoint.peekFragment())
        XCTAssertEqual(endpoint.peekFragment(), grant, "peeking twice offers the same fragment")
        XCTAssertFalse(endpoint.commitFragment(Data([0x40, 0])), "only the offered fragment can be committed")
        XCTAssertTrue(endpoint.commitFragment(grant))
        XCTAssertNil(endpoint.peekFragment())
        XCTAssertEqual(endpoint.metrics(now: 0).grantsSent, 1)
    }

    func testBackToBackEndpointsDeliverExactBytesBothWays() throws {
        for writeLength in [20, 185] {
            let config = BLEFlowConfiguration(maximumDataMessageLength: 300, receiveWindow: 1_000, sendBufferLimit: 2_000)
            var mac = BLEFlowEndpoint(configuration: config, maximumWriteLength: writeLength, creditMode: .plaintext)
            var phone = BLEFlowEndpoint(configuration: config, maximumWriteLength: writeLength, creditMode: .plaintext)
            let upstream = payload(20_000, seed: 1)
            let downstream = payload(15_000, seed: 2)
            var upOffset = 0
            var downOffset = 0
            var atPhone = Data()
            var atMac = Data()
            var controlAtPhone: [Data] = []
            var controlSent: [Data] = []

            var round = 0
            while atPhone.count < upstream.count || atMac.count < downstream.count {
                round += 1
                guard round < 50_000 else {
                    XCTFail("no progress at write length \(writeLength)")
                    break
                }
                let now = TimeInterval(round) * 0.01
                // The Mac writes whole messages; the iPhone hands over a stream larger than one message.
                while upOffset < upstream.count {
                    let end = min(upOffset + 137, upstream.count)
                    guard try mac.enqueueData(upstream.subdata(in: upOffset..<end), now: now) else { break }
                    upOffset = end
                }
                if downOffset < downstream.count {
                    let end = min(downOffset + 700, downstream.count)
                    if try phone.enqueueDataStream(downstream.subdata(in: downOffset..<end), now: now) { downOffset = end }
                }
                if round % 10 == 0 {
                    let control = Data([UInt8(truncatingIfNeeded: round / 10)])
                    XCTAssertTrue(try mac.sendControl(control))
                    controlSent.append(control)
                }

                // The link takes three fragments each way per round.
                for _ in 0..<3 {
                    if let fragment = mac.nextFragment() {
                        XCTAssertLessThanOrEqual(fragment.count, writeLength)
                        if case .control(let message)? = try phone.receive(fragment, now: now) { controlAtPhone.append(message) }
                    }
                    if let fragment = phone.nextFragment() {
                        XCTAssertLessThanOrEqual(fragment.count, writeLength)
                        _ = try mac.receive(fragment, now: now)
                    }
                }
                XCTAssertLessThanOrEqual(phone.metrics(now: now).unreadDataBytes, 1_000)
                XCTAssertLessThanOrEqual(mac.metrics(now: now).unreadDataBytes, 1_000)
                while let message = phone.readData() { atPhone.append(message) }
                while let message = mac.readData() { atMac.append(message) }
            }

            // Only control (grants, the last control message) can still be queued.
            while let fragment = mac.nextFragment() {
                if case .control(let message)? = try phone.receive(fragment, now: 1_000) { controlAtPhone.append(message) }
            }

            XCTAssertEqual(atPhone, upstream, "write length \(writeLength)")
            XCTAssertEqual(atMac, downstream, "write length \(writeLength)")
            XCTAssertFalse(controlSent.isEmpty)
            XCTAssertEqual(controlAtPhone, controlSent)
            let macMetrics = mac.metrics(now: 0)
            let phoneMetrics = phone.metrics(now: 0)
            XCTAssertEqual(macMetrics.dataBytesSent, UInt64(upstream.count))
            XCTAssertEqual(phoneMetrics.dataBytesReceived, UInt64(upstream.count))
            XCTAssertEqual(phoneMetrics.dataBytesSent, UInt64(downstream.count))
            XCTAssertEqual(macMetrics.dataBytesReceived, UInt64(downstream.count))
            XCTAssertGreaterThan(macMetrics.grantsReceived, 10, "a 1,000-byte window was refilled many times")
            XCTAssertGreaterThan(phoneMetrics.grantsReceived, 10)
            XCTAssertNil(mac.failure)
            XCTAssertNil(phone.failure)
        }
    }
}
