import Foundation
import XCTest
import TopspotCore

/// B2.4 adapter gaps in the flow layer: checking control-queue room before a message is sealed
/// (so no Noise nonce is spent on a message the queue then refuses), and cutting a BLE data
/// session's pending data at a boundary while the link stays up.
final class BLEFlowRoomTests: XCTestCase {

    private func payload(_ count: Int, seed: UInt8 = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 3 &+ Int(seed) &* 17) })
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

    /// Fragment bytes `BLEFragmenter` produces for a control message of `count` bytes plus its
    /// 1-byte flow envelope.
    private func fragmentBytes(_ count: Int, writeLength: Int) throws -> Int {
        try BLEFragmenter.fragments(of: Data(count: count + 1), channel: .control, messageID: 0,
                                    maximumWriteLength: writeLength).reduce(0) { $0 + $1.count }
    }

    // MARK: Control room

    func testSealedLengthMatchesTheControlEnvelope() {
        XCTAssertEqual(BLESealedControl.overhead, 17)
        XCTAssertEqual(BLESealedControl.sealedLength(plaintextLength: 0), 17)
        // A sealed grant is the 27-byte case D21 reserves room for.
        XCTAssertEqual(BLESealedControl.sealedLength(plaintextLength: BLECreditGrant.encodedLength), 27)
        XCTAssertLessThanOrEqual(BLESealedControl.sealedLength(plaintextLength: BLECreditGrant.encodedLength),
                                 BLECreditGrant.maximumSealedLength)
    }

    func testControlWireLengthIsExact() throws {
        let endpoint = BLEFlowEndpoint(maximumWriteLength: 20)
        // 15 bytes + envelope fill the first 20-byte write; one more byte needs a continuation.
        XCTAssertEqual(endpoint.controlWireLength(byteCount: 15), 20)
        XCTAssertEqual(endpoint.controlWireLength(byteCount: 16), 23)
        XCTAssertEqual(endpoint.controlWireLength(byteCount: 0), 5)
        for writeLength in [20, 23, 64, 185, 512] {
            let sized = BLEFlowEndpoint(maximumWriteLength: writeLength)
            for count in 0...600 {
                XCTAssertEqual(sized.controlWireLength(byteCount: count), try fragmentBytes(count, writeLength: writeLength),
                               "write length \(writeLength), \(count) bytes")
            }
        }
    }

    /// `canQueueControl` agrees with a real `sendControl` for every size, at every fill level
    /// and write length, so it is an exact answer, not a bound.
    func testCanQueueControlMatchesTheQueueExactly() throws {
        let config = BLEFlowConfiguration(maximumControlMessageLength: 300, controlQueueLimit: 700)
        for writeLength in [20, 23, 185] {
            var endpoint = BLEFlowEndpoint(configuration: config, maximumWriteLength: writeLength)
            var levels = 0
            while true {
                for count in 0...300 {
                    var copy = endpoint
                    let predicted = endpoint.canQueueControl(byteCount: count)
                    XCTAssertEqual(predicted, try copy.sendControl(Data(repeating: 0xAB, count: count)),
                                   "write length \(writeLength), level \(levels), \(count) bytes")
                    if predicted {
                        XCTAssertEqual(copy.freeControlQueueBytes,
                                       endpoint.freeControlQueueBytes - endpoint.controlWireLength(byteCount: count))
                    }
                }
                XCTAssertFalse(endpoint.canQueueControl(byteCount: 301), "over the message limit")
                XCTAssertFalse(endpoint.canQueueControl(byteCount: -1))
                guard try endpoint.sendControl(Data(repeating: 1, count: 90 + levels * 7)) else { break }
                levels += 1
            }
            XCTAssertGreaterThan(levels, 2, "write length \(writeLength)")
            XCTAssertLessThan(endpoint.freeControlQueueBytes, endpoint.controlWireLength(byteCount: 90 + levels * 7))
        }
    }

    /// Fills the queue so the free room is exactly one message's wire length, then shows that
    /// message fits and one byte more does not.
    func testExactBoundary() throws {
        let config = BLEFlowConfiguration(maximumControlMessageLength: 100, controlQueueLimit: 300)
        var endpoint = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
        XCTAssertEqual(endpoint.freeControlQueueBytes, 300)
        XCTAssertTrue(try endpoint.sendControl(Data(count: 99)))
        func exactFit(_ endpoint: BLEFlowEndpoint) -> Int? {
            (0...100).last { endpoint.controlWireLength(byteCount: $0) == endpoint.freeControlQueueBytes }
        }
        var fillers = 0
        while exactFit(endpoint) == nil {
            XCTAssertTrue(try endpoint.sendControl(Data()))
            fillers += 1
            XCTAssertLessThan(fillers, 100)
        }
        let length = try XCTUnwrap(exactFit(endpoint))
        XCTAssertTrue(endpoint.canQueueControl(byteCount: length))
        XCTAssertFalse(endpoint.canQueueControl(byteCount: length + 1))

        var calls = 0
        XCTAssertFalse(try endpoint.sendSealedControl(maximumLength: length + 1) {
            calls += 1
            return Data(count: length + 1)
        })
        XCTAssertEqual(calls, 0, "no room: nothing is sealed")
        XCTAssertTrue(try endpoint.sendSealedControl(maximumLength: length) {
            calls += 1
            return Data(repeating: 0x5A, count: length)
        })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(endpoint.freeControlQueueBytes, 0)
        XCTAssertFalse(endpoint.canQueueControl(byteCount: 0))
    }

    func testSealedControlIsSealedOnlyWithRoomAndDeliveredIntact() throws {
        let config = BLEFlowConfiguration(maximumControlMessageLength: 100, controlQueueLimit: 300)
        var sender = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
        var receiver = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
        var nonce: UInt8 = 0
        func seal() -> Data {
            nonce &+= 1
            return Data([0x03, nonce]) + Data(repeating: nonce, count: 38)
        }

        XCTAssertTrue(try sender.sendSealedControl(maximumLength: 40) { seal() })
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 0), [.control(Data([0x03, 1]) + Data(repeating: 1, count: 38))])

        // Fill the queue; a refused attempt spends no nonce and leaves the queue as it was.
        while sender.canQueueControl(byteCount: 40) { XCTAssertTrue(try sender.sendControl(Data(count: 40))) }
        let free = sender.freeControlQueueBytes
        XCTAssertFalse(try sender.sendSealedControl(maximumLength: 40) { seal() })
        XCTAssertEqual(nonce, 1)
        XCTAssertEqual(sender.freeControlQueueBytes, free)

        // Once the link drains, the same message goes, with the next nonce, after the filler.
        _ = try drain(&sender, into: &receiver, now: 1)
        XCTAssertEqual(sender.freeControlQueueBytes, config.controlQueueLimit)
        XCTAssertTrue(try sender.sendSealedControl(maximumLength: 40) { seal() })
        let delivered = try drain(&sender, into: &receiver, now: 2)
        XCTAssertEqual(delivered, [.control(Data([0x03, 2]) + Data(repeating: 2, count: 38))])
        XCTAssertNil(receiver.failure)
    }

    /// Every way a reservation can end leaves no room reserved and nothing queued.
    func testReservationIsNeverLeaked() throws {
        struct SealFailed: Error {}
        let config = BLEFlowConfiguration(maximumControlMessageLength: 100, controlQueueLimit: 300)
        var endpoint = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        let limit = config.controlQueueLimit
        var calls = 0

        // The sealing closure has nothing to seal (no session yet).
        XCTAssertFalse(try endpoint.sendSealedControl(maximumLength: 50) {
            calls += 1
            return nil
        })
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)

        // The sealing closure throws: rethrown, nothing queued.
        XCTAssertThrowsError(try endpoint.sendSealedControl(maximumLength: 50) {
            calls += 1
            throw SealFailed()
        }) { XCTAssertTrue($0 is SealFailed) }
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)

        // Sealed longer than reserved: refused, nothing queued, the endpoint not failed.
        XCTAssertThrowsError(try endpoint.sendSealedControl(maximumLength: 50) {
            calls += 1
            return Data(count: 51)
        }) { XCTAssertEqual($0 as? BLEFlowError, .sealedControlTooLarge(51)) }
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)
        XCTAssertNil(endpoint.failure)

        // A reservation that can never fit is refused before sealing.
        XCTAssertThrowsError(try endpoint.sendSealedControl(maximumLength: 101) {
            calls += 1
            return Data(count: 1)
        }) { XCTAssertEqual($0 as? BLEFlowError, .controlMessageTooLarge(101)) }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)

        // The stepwise form refuses a sealed message the queue cannot take.
        while endpoint.canQueueControl(byteCount: 10) { XCTAssertTrue(try endpoint.sendControl(Data(count: 10))) }
        let free = endpoint.freeControlQueueBytes
        XCTAssertThrowsError(try endpoint.queueSealedControl(Data(count: 10), reservedLength: 10)) {
            XCTAssertEqual($0 as? BLEFlowError, .sealedControlNotQueued)
        }
        XCTAssertEqual(endpoint.freeControlQueueBytes, free)

        // A shorter sealed message than reserved takes only its own room; then all drains.
        while endpoint.nextFragment() != nil {}
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)
        XCTAssertTrue(try endpoint.sendSealedControl(maximumLength: 100) { Data(count: 20) })
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit - endpoint.controlWireLength(byteCount: 20))
        while endpoint.nextFragment() != nil {}
        XCTAssertEqual(endpoint.freeControlQueueBytes, limit)
        XCTAssertTrue(endpoint.canQueueControl(byteCount: 100))
    }

    /// Under sealed credit an owed grant still finds room after application control is queued
    /// with the room check, and a control message sealed with room never fails the flow.
    func testRoomCheckLeavesSealedGrantsWorking() throws {
        let config = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 400, maximumControlMessageLength: 100,
                                          controlQueueLimit: 300)
        var endpoint = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
        try endpoint.negotiateCredit(sealed: true)
        while endpoint.canQueueControl(byteCount: 30) { XCTAssertTrue(try endpoint.sendControl(Data(count: 30))) }
        XCTAssertNil(endpoint.sealedGrantDue(), "no room: the grant stays owed")
        while endpoint.nextFragment() != nil {}
        let grant = try XCTUnwrap(endpoint.sealedGrantDue())
        try endpoint.queueSealedGrant(grant, sealed: Data(count: BLESealedControl.sealedLength(plaintextLength: 10)))
        XCTAssertTrue(try endpoint.sendSealedControl(maximumLength: 30) { Data(count: 30) })
        XCTAssertNil(endpoint.failure)
        XCTAssertEqual(endpoint.metrics(now: 0).grantsSent, 1)
    }

    // MARK: Cutting data

    private let config = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 1_000, sendBufferLimit: 1_000)

    /// A plaintext-credit pair that has exchanged initial grants: 1,000 bytes of credit each way.
    private func grantedPair() throws -> (BLEFlowEndpoint, BLEFlowEndpoint) {
        var sender = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20, creditMode: .plaintext)
        XCTAssertEqual(try drain(&receiver, into: &sender, now: 0), [.creditGranted])
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 0), [.creditGranted])
        XCTAssertEqual(sender.metrics(now: 0).availableCredit, 1_000)
        return (sender, receiver)
    }

    func testCutDropsUnwrittenDataAndRefundsCredit() throws {
        var (sender, receiver) = try grantedPair()
        for seed in 0..<3 { XCTAssertTrue(try sender.enqueueData(payload(100, seed: UInt8(seed)), now: 1)) }
        // Peeking releases the first message to the link; nothing is written yet.
        let peeked = try XCTUnwrap(sender.peekFragment())
        XCTAssertEqual(sender.metrics(now: 1).availableCredit, 900)

        XCTAssertEqual(sender.cutPendingData(),
                       BLEDataCut(droppedUnreleasedBytes: 200, droppedReleasedBytes: 100, cutMessageInFlight: false))
        let metrics = sender.metrics(now: 2)
        XCTAssertEqual(metrics.queuedDataBytes, 0)
        XCTAssertEqual(metrics.oldestQueuedAge, 0)
        XCTAssertEqual(metrics.availableCredit, 1_000, "unsent data keeps its credit")
        XCTAssertFalse(metrics.isCreditStalled)
        XCTAssertEqual(metrics.dataBytesSent, 0)
        XCTAssertEqual(sender.freeSendBufferBytes, 1_000)
        XCTAssertFalse(sender.commitFragment(peeked), "a fragment peeked before the cut cannot be written")
        XCTAssertNil(sender.peekFragment())
        XCTAssertEqual(receiver.discardInboundData(), 0, "nothing of the old session reached the peer")

        // The next data session starts clean and has its whole window.
        var fresh: [Data] = []
        for seed in 10..<20 {
            let message = payload(100, seed: UInt8(seed))
            XCTAssertTrue(try sender.enqueueData(message, now: 3))
            fresh.append(message)
        }
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 3), [BLEFlowInbound](repeating: .dataAvailable, count: 10))
        var received: [Data] = []
        while let message = receiver.readData() { received.append(message) }
        XCTAssertEqual(received, fresh)
        XCTAssertNil(receiver.failure)
    }

    func testCutMidMessageWithPeerDiscardKeepsBothEndsInStep() throws {
        var (sender, receiver) = try grantedPair()
        XCTAssertTrue(try sender.enqueueData(payload(100, seed: 1), now: 1))
        XCTAssertTrue(try sender.enqueueData(payload(60, seed: 2), now: 1))
        // Two of the first message's fragments reach the peer: 16 + 18 payload bytes.
        for _ in 0..<2 { XCTAssertNil(try receiver.receive(try XCTUnwrap(sender.nextFragment()), now: 1)) }

        XCTAssertEqual(sender.cutPendingData(),
                       BLEDataCut(droppedUnreleasedBytes: 60, droppedReleasedBytes: 100, cutMessageInFlight: true))
        var metrics = sender.metrics(now: 2)
        XCTAssertEqual(metrics.availableCredit, 1_000, "the peer never counts a message it did not get whole")
        XCTAssertEqual(metrics.dataBytesSent, 34, "what was written stays counted")
        XCTAssertEqual(metrics.queuedDataBytes, 0)

        // A control message marks the boundary; the peer drops its partial data when it reads it.
        XCTAssertTrue(try sender.sendControl(Data("rearm".utf8)))
        XCTAssertEqual(try receiver.receive(try XCTUnwrap(sender.nextFragment()), now: 2), .control(Data("rearm".utf8)))
        XCTAssertEqual(receiver.discardInboundData(), 34)

        // Exactly the whole window is usable afterwards: no credit was lost or double counted.
        var fresh: [Data] = []
        for seed in 20..<30 {
            let message = payload(100, seed: UInt8(seed))
            XCTAssertTrue(try sender.enqueueData(message, now: 3))
            fresh.append(message)
        }
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 3), [BLEFlowInbound](repeating: .dataAvailable, count: 10))
        metrics = sender.metrics(now: 3)
        XCTAssertEqual(metrics.availableCredit, 0)
        XCTAssertEqual(metrics.queuedDataBytes, 0)
        var received: [Data] = []
        while let message = receiver.readData() { received.append(message) }
        XCTAssertEqual(received, fresh)
        XCTAssertEqual(receiver.metrics(now: 3).dataBytesReceived, 1_000)
        XCTAssertNil(receiver.failure)

        // Reading returns the window, and data keeps flowing.
        XCTAssertEqual(try drain(&receiver, into: &sender, now: 4), [.creditGranted])
        XCTAssertEqual(sender.metrics(now: 4).availableCredit, 1_000)
    }

    /// A peer that misses the boundary is failed, never handed a spliced message.
    func testCutMidMessageWithoutPeerDiscardFailsClosed() throws {
        var (sender, receiver) = try grantedPair()
        XCTAssertTrue(try sender.enqueueData(payload(100), now: 1))
        XCTAssertNil(try receiver.receive(try XCTUnwrap(sender.nextFragment()), now: 1))
        XCTAssertTrue(sender.cutPendingData().cutMessageInFlight)
        XCTAssertTrue(try sender.enqueueData(payload(50, seed: 4), now: 2))
        XCTAssertThrowsError(try drain(&sender, into: &receiver, now: 2)) {
            XCTAssertEqual($0 as? BLEFlowError, .framing(.interleavedMessage(.data)))
        }
        XCTAssertNil(receiver.readData())
    }

    func testCutNeverDropsControl() throws {
        var (sender, receiver) = try grantedPair()
        XCTAssertTrue(try sender.enqueueData(payload(100), now: 1))
        XCTAssertTrue(try sender.sendControl(Data("mode".utf8)))
        _ = sender.peekFragment()  // releases the data message behind the control message
        XCTAssertEqual(sender.cutPendingData().droppedReleasedBytes, 100)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 2), [.control(Data("mode".utf8))])
        XCTAssertNil(receiver.readData())

        // A partial control message on the receiving end survives a data discard.
        let message = Data(repeating: 0x42, count: 60)
        XCTAssertTrue(try sender.sendControl(message))
        let first = try XCTUnwrap(sender.nextFragment())
        XCTAssertNil(try receiver.receive(first, now: 3))
        XCTAssertEqual(receiver.discardInboundData(), 0)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 3), [.control(message)])
        XCTAssertNil(receiver.failure)
    }

    /// Unread data dropped at a boundary counts as read, so its credit goes back to the peer.
    func testDiscardingUnreadDataReturnsItsCredit() throws {
        let small = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 200, sendBufferLimit: 1_000)
        var sender = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: small, maximumWriteLength: 20, creditMode: .plaintext)
        _ = try drain(&receiver, into: &sender, now: 0)
        _ = try drain(&sender, into: &receiver, now: 0)
        for seed in 0..<3 { XCTAssertTrue(try sender.enqueueData(payload(100, seed: UInt8(seed)), now: 1)) }
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 1), [.dataAvailable, .dataAvailable])
        XCTAssertTrue(sender.metrics(now: 1).isCreditStalled)

        XCTAssertEqual(receiver.discardInboundData(), 200)
        XCTAssertNil(receiver.readData())
        XCTAssertEqual(receiver.metrics(now: 1).unreadDataBytes, 0)
        XCTAssertEqual(try drain(&receiver, into: &sender, now: 2), [.creditGranted])
        XCTAssertEqual(sender.metrics(now: 2).availableCredit, 200)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 2), [.dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(100, seed: 2))
    }

    /// The sealed-credit path keeps its accounting across a cut too.
    func testCutUnderSealedCredit() throws {
        var sender = BLEFlowEndpoint(configuration: config, maximumWriteLength: 20)
        try sender.negotiateCredit(sealed: true)
        XCTAssertEqual(try sender.receiveSealedGrant(BLECreditGrant(limit: 300).encoded()), .creditGranted)
        XCTAssertTrue(try sender.enqueueData(payload(100), now: 0))
        XCTAssertTrue(try sender.enqueueData(payload(100, seed: 1), now: 0))
        _ = try XCTUnwrap(sender.nextFragment())
        XCTAssertEqual(sender.metrics(now: 0).availableCredit, 200)
        XCTAssertEqual(sender.cutPendingData(),
                       BLEDataCut(droppedUnreleasedBytes: 100, droppedReleasedBytes: 100, cutMessageInFlight: true))
        XCTAssertEqual(sender.metrics(now: 0).availableCredit, 300)
        XCTAssertEqual(sender.creditMode, .sealed, "a cut changes nothing but data")
        XCTAssertNil(try sender.receiveSealedGrant(BLECreditGrant(limit: 300).encoded()), "repeated grant still ignored")
    }

    func testCutAfterFailureChangesNothing() throws {
        var (sender, receiver) = try grantedPair()
        XCTAssertTrue(try sender.enqueueData(payload(100), now: 1))
        let parts = try BLEFragmenter.fragments(of: payload(40), channel: .data, messageID: 9, maximumWriteLength: 20)
        XCTAssertThrowsError(try sender.receive(parts[1], now: 1))
        let failure = try XCTUnwrap(sender.failure)
        XCTAssertEqual(sender.cutPendingData(), BLEDataCut())
        XCTAssertEqual(sender.discardInboundData(), 0)
        XCTAssertEqual(sender.failure, failure)
        XCTAssertThrowsError(try sender.enqueueData(payload(1), now: 2))
        XCTAssertEqual(receiver.discardInboundData(), 0)
    }

    /// The soft cancel keeps its contract: a message already being written finishes.
    func testCancelStillFinishesTheMessageInFlight() throws {
        var (sender, receiver) = try grantedPair()
        XCTAssertTrue(try sender.enqueueData(payload(100), now: 1))
        XCTAssertTrue(try sender.enqueueData(payload(100, seed: 1), now: 1))
        XCTAssertNil(try receiver.receive(try XCTUnwrap(sender.nextFragment()), now: 1))
        XCTAssertEqual(sender.cancelPendingData(), 100)
        XCTAssertEqual(try drain(&sender, into: &receiver, now: 2), [.dataAvailable])
        XCTAssertEqual(receiver.readData(), payload(100))
        // Nothing is left to cut once the message has been written whole.
        XCTAssertEqual(sender.cutPendingData(), BLEDataCut())
        XCTAssertEqual(sender.metrics(now: 2).availableCredit, 900)
    }
}
