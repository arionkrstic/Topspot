import Foundation
import XCTest
import TopspotCore
@testable import TopspotBluetooth

/// Exercises the shipping adapter pump, not a second implementation. No radio, keys or
/// timing assumptions: application-control payloads stay opaque to BLELinkCore.
final class BLELinkPumpTests: XCTestCase {
    private final class Radio: BLELinkCore {
        var budget = 0
        var writable = true
        var writes: [Data] = []
        override var isLinkOpen: Bool { true }
        override var canWrite: Bool { writable }
        override func write(_ fragment: Data, on channel: BLEChannel) -> Bool {
            guard budget > 0 else { return false }
            budget -= 1
            writes.append(fragment)
            return true
        }
    }

    func testDeferredGrantLeavesWithLastWritableCallback() throws {
        for partialDrain in [false, true] {
            let radio = Radio(clock: { 0 })
            let config = BLEFlowConfiguration(maximumDataMessageLength: 16, receiveWindow: 32,
                                              maximumControlMessageLength: 100, controlQueueLimit: 1)
            radio.flow = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
            let ordinary = Data([0x42])
            var ordinaryCount = 0
            while try radio.send(ordinary, on: .control) { ordinaryCount += 1 }
            XCTAssertGreaterThan(ordinaryCount, 1)

            var grantCount = 0
            let opaqueGrant = Data(repeating: 0xA5, count: 27)
            radio.sealCredit = { bytes in
                XCTAssertEqual(try? BLECreditGrant.decode(bytes).limit, 32)
                grantCount += 1
                return opaqueGrant
            }
            radio.negotiateCredit(sealed: true)
            XCTAssertEqual(grantCount, 0, "never seal before room is available")
            if partialDrain {
                radio.budget = 1
                radio.linkWritable()
                XCTAssertEqual(radio.writes.count, 1)
                XCTAssertEqual(grantCount, 0)
            }
            // One readiness notification; nothing else is scheduled on this quiet link.
            radio.budget = .max
            radio.linkWritable()
            XCTAssertEqual(grantCount, 1)
            XCTAssertEqual(radio.flowMetrics.grantsSent, 1)
            var receiver = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
            var received: [Data] = []
            for fragment in radio.writes {
                if case .control(let message)? = try receiver.receive(fragment, now: 0) {
                    received.append(message)
                }
            }
            XCTAssertEqual(received, Array(repeating: ordinary, count: ordinaryCount) + [opaqueGrant])
            let completedCount = radio.writes.count
            radio.linkWritable()
            XCTAssertEqual(radio.writes.count, completedCount, "no duplicate grant when already drained")
        }
    }

    func testFinalByteResumesAfterPartialGrantAndAgreedDataSwitch() throws {
        let a = Radio(clock: { 0 }), b = Radio(clock: { 0 })
        let config = BLEFlowConfiguration(maximumDataMessageLength: 32, receiveWindow: 32)
        let boundary = Data([0xBA])
        var received: [Data] = []
        var discarded = 0
        // Placeholders let us test grant fragmentation without adding a crypto dependency.
        // Only grants minted by these two fixture endpoints have an entry.
        var issued: [Data: Data] = [:]
        for radio in [a, b] {
            radio.flow = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
            radio.budget = .max
            radio.sealCredit = { grant in
                let token = Data(repeating: UInt8(issued.count), count: 27)
                issued[token] = grant
                return token
            }
            radio.onProtocolError = { XCTFail("Unexpected flow failure: " + String(describing: $0)) }
            radio.onMessage = { [weak radio] channel, message in
                if channel == .data { received.append(message) }
                else if message == boundary { discarded += radio?.discardInboundData() ?? 0 }
                else if let grant = issued[message] { radio?.receiveSealedCredit(grant) }
                else { XCTFail("Unexpected control message") }
            }
            radio.negotiateCredit(sealed: true)
        }
        // Deliver only accepted fragments, outside write(), as CoreBluetooth does on its queue.
        func deliver(_ from: Radio, to: Radio) throws {
            let fragments = from.writes
            from.writes.removeAll()
            for fragment in fragments {
                let flags = try XCTUnwrap(fragment.first)
                to.linkReceive(fragment, on: try XCTUnwrap(BLEChannel(rawValue: flags & 0x3F)))
            }
        }
        try deliver(a, to: b)
        try deliver(b, to: a)

        a.budget = 1
        XCTAssertTrue(try a.send(Data(repeating: 1, count: 32), on: .data))
        try deliver(a, to: b) // The first 16 bytes, but not a complete message.
        XCTAssertTrue(received.isEmpty)
        XCTAssertTrue(a.cutPendingData().cutMessageInFlight)
        XCTAssertTrue(try a.send(boundary, on: .control))
        let fresh = Data(repeating: 2, count: 32), tail = Data([3])
        XCTAssertTrue(try a.send(fresh, on: .data))
        XCTAssertTrue(try a.send(tail, on: .data))
        a.budget = .max
        a.linkWritable()
        XCTAssertTrue(a.flowMetrics.isCreditStalled)
        XCTAssertEqual(a.flowMetrics.availableCredit, 0)

        b.budget = 0
        try deliver(a, to: b)
        XCTAssertEqual(discarded, 16, "cut away the old partial message at the boundary")
        XCTAssertEqual(received, [fresh])
        b.budget = 1
        b.linkWritable()
        try deliver(b, to: a)
        XCTAssertTrue(a.writes.isEmpty, "a partial grant must not release the final byte")
        b.budget = .max
        b.linkWritable()
        try deliver(b, to: a) // Finishing the grant alone must resume a's pump.
        try deliver(a, to: b)
        XCTAssertEqual(received, [fresh, tail])
        XCTAssertEqual(a.queuedDataBytes, 0)
        XCTAssertFalse(a.flowMetrics.isCreditStalled)
    }
}
