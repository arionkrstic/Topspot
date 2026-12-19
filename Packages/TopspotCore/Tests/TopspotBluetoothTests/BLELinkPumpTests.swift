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
}
