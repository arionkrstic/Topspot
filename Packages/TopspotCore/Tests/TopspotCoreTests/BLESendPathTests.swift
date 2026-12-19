import Foundation
import XCTest
import TopspotCore

// The BLE send pass (docs/EFFICIENCY.md, "BLE path pass", #48–#54): `nextFragment()` moves the
// head out instead of copying it, `commitFragment(_:)` compares the head in place, the committed
// fragment's channel and header come from its queue and the released message's state instead
// of its flags byte, the mid-message offer returns first, and the queue compacts on push. These
// tests drive a sending endpoint at random against a reference sender written here from the
// documented behaviour (credit per message, one released message at a time, control first,
// cumulative grants, failure drops data), comparing every fragment, outcome, error and metric
// after every step. Helpers are prefixed `bsp`/`BSP` so no other test file's is shadowed.

/// The documented fragment layout: `[flags][id]`, `[length:2]` big-endian on the first fragment,
/// then payload up to the write length; flags 0x80 first, 0x40 last, low six bits the channel.
private func bspFragments(_ message: [UInt8], channel: UInt8, id: UInt8, write: Int) -> [[UInt8]] {
    var result: [[UInt8]] = []
    var offset = 0
    repeat {
        let first = offset == 0
        var fragment: [UInt8] = first ? [channel | 0x80, id, UInt8(message.count >> 8), UInt8(message.count & 0xFF)]
                                      : [channel, id]
        let end = min(message.count, offset + write - fragment.count)
        fragment += message[offset..<end]
        if end == message.count { fragment[0] |= 0x40 }
        result.append(fragment)
        offset = end
    } while offset < message.count
    return result
}

/// A plaintext credit grant as documented: `[0xC7][version 1][limit:8 big-endian]`.
private func bspGrant(_ limit: UInt64) -> [UInt8] {
    [0xC7, 0x01] + (0..<8).map { UInt8(truncatingIfNeeded: limit >> UInt64(56 - 8 * $0)) }
}

/// `bytes` as a slice of a larger buffer, starting at index `offset`.
private func bspSlice(_ bytes: [UInt8], offset: Int) -> Data {
    let backing = Data(repeating: 0x3C, count: offset) + Data(bytes) + Data([0xC3, 0xC3])
    return backing[offset..<(offset + bytes.count)]
}

private func bspBytes(_ random: inout SplitMix64, _ count: Int) -> [UInt8] {
    (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
}

/// A call's value or its `BLEFlowError`, so outcomes and errors compare in one assertion.
private func bspRun<T>(_ body: () throws -> T) -> Result<T, BLEFlowError> {
    do {
        return .success(try body())
    } catch let error as BLEFlowError {
        return .failure(error)
    } catch {
        XCTFail("unexpected error \(error)")
        return .failure(.emptyControlEnvelope)
    }
}

/// Everything a sending endpoint shows, in one comparable value.
private struct BSPFigures: Equatable {
    var queued: Int, age: TimeInterval
    var dataSent: UInt64, dataReceived: UInt64, controlSent: UInt64, controlReceived: UInt64
    var stalls: Int, stalled: Bool, credit: UInt64, unread: Int, grantsSent: Int, grantsReceived: Int
    var freeSend: Int, freeControl: Int, failure: BLEFlowError?

    init(_ endpoint: BLEFlowEndpoint, now: TimeInterval) {
        let m = endpoint.metrics(now: now)
        queued = m.queuedDataBytes; age = m.oldestQueuedAge
        dataSent = m.dataBytesSent; dataReceived = m.dataBytesReceived
        controlSent = m.controlBytesSent; controlReceived = m.controlBytesReceived
        stalls = m.creditStalls; stalled = m.isCreditStalled; credit = m.availableCredit
        unread = m.unreadDataBytes; grantsSent = m.grantsSent; grantsReceived = m.grantsReceived
        freeSend = endpoint.freeSendBufferBytes; freeControl = endpoint.freeControlQueueBytes
        failure = endpoint.failure
    }

    init(_ reference: BSPSender, now: TimeInterval) {
        var oldest = reference.releasedAt
        if let head = reference.pending.first { oldest = min(oldest ?? head.at, head.at) }
        queued = reference.pendingBytes + reference.data.reduce(0) { $0 + $1.count }
        age = oldest.map { max(0, now - $0) } ?? 0
        dataSent = reference.dataSent; dataReceived = 0
        controlSent = reference.controlSent; controlReceived = reference.controlReceived
        stalls = reference.stalls; stalled = reference.stalled; credit = reference.creditLimit - reference.sentTotal
        unread = 0; grantsSent = reference.grantsSent; grantsReceived = reference.grantsReceived
        freeSend = reference.failure == nil ? reference.configuration.sendBufferLimit - reference.pendingBytes : 0
        freeControl = reference.configuration.controlQueueLimit - reference.controlQueued
        failure = reference.failure
    }
}

/// The sending half of `BLEFlowEndpoint` as documented, kept as plainly as possible: arrays of
/// byte arrays, sums recomputed on every read, the flags byte read for every header. It never
/// receives data, so the only grant it owes is its initial one (plaintext mode only).
private struct BSPSender {
    let configuration: BLEFlowConfiguration
    var write: Int
    let sealed: Bool
    var pending: [(bytes: [UInt8], at: TimeInterval)] = []
    var control: [[UInt8]] = []
    var data: [[UInt8]] = []
    var controlID: UInt8 = 0, dataID: UInt8 = 0
    var releasedAt: TimeInterval?
    var releasedLength = 0
    var releasedWritten = false
    var sentTotal: UInt64 = 0, creditLimit: UInt64 = 0
    var stalled = false, stalls = 0
    var grantOwed = true, advertised: UInt64 = 0
    var failure: BLEFlowError?
    var dataSent: UInt64 = 0, controlSent: UInt64 = 0, controlReceived: UInt64 = 0
    var grantsSent = 0, grantsReceived = 0

    init(configuration: BLEFlowConfiguration, write: Int, sealed: Bool) {
        self.configuration = configuration
        self.write = write
        self.sealed = sealed
    }

    var pendingBytes: Int { pending.reduce(0) { $0 + $1.bytes.count } }
    var controlQueued: Int { control.reduce(0) { $0 + $1.count } }
    var head: [UInt8]? { control.first ?? data.first }

    mutating func queueControl(_ message: [UInt8]) -> Bool {
        let fragments = bspFragments(message, channel: 0, id: controlID, write: write)
        guard controlQueued + fragments.reduce(0, { $0 + $1.count }) <= configuration.controlQueueLimit else { return false }
        control += fragments
        controlID &+= 1
        return true
    }

    mutating func enqueueData(_ bytes: [UInt8], now: TimeInterval) throws -> Bool {
        if let failure { throw failure }
        guard !bytes.isEmpty else { throw BLEFlowError.emptyDataMessage }
        guard bytes.count <= configuration.maximumDataMessageLength else { throw BLEFlowError.dataMessageTooLarge(bytes.count) }
        guard bytes.count <= configuration.sendBufferLimit - pendingBytes else { return false }
        pending.append((bytes, now))
        return true
    }

    mutating func enqueueStream(_ bytes: [UInt8], now: TimeInterval) throws -> Bool {
        if let failure { throw failure }
        guard bytes.count <= configuration.sendBufferLimit - pendingBytes else { return false }
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + configuration.maximumDataMessageLength, bytes.count)
            pending.append((Array(bytes[offset..<end]), now))
            offset = end
        }
        return true
    }

    mutating func sendControl(_ message: [UInt8]) throws -> Bool {
        guard message.count <= configuration.maximumControlMessageLength else {
            throw BLEFlowError.controlMessageTooLarge(message.count)
        }
        return queueControl([0x00] + message)
    }

    /// `peekFragment()`: stage the owed plaintext grant, release the next message if no data is
    /// in the outbox and credit covers it, then the head, control first.
    mutating func offer() -> [UInt8]? {
        if !sealed, grantOwed, failure == nil {
            let limit = UInt64(configuration.receiveWindow)  // nothing read: the ceiling is the window
            if limit <= advertised {
                grantOwed = false
            } else if queueControl(bspGrant(limit)) {
                advertised = limit
                grantOwed = false
                grantsSent += 1
            }
        }
        if failure != nil || pending.isEmpty {
            stalled = false
        } else if data.isEmpty {
            let message = pending[0]
            let cost = UInt64(message.bytes.count)
            if creditLimit - sentTotal < cost {
                if !stalled { stalls += 1 }
                stalled = true
            } else {
                pending.removeFirst()
                data = bspFragments(message.bytes, channel: 1, id: dataID, write: write)
                dataID &+= 1
                sentTotal += cost
                releasedAt = message.at
                releasedLength = message.bytes.count
                releasedWritten = false
                stalled = false
            }
        }
        return head
    }

    /// `commitFragment(_:)`: the head is removed only if `fragment` has its bytes.
    mutating func commit(_ fragment: [UInt8]) -> Bool {
        guard let head, head == fragment else { return false }
        if !control.isEmpty {
            control.removeFirst()
            controlSent += UInt64(head.count)
        } else {
            data.removeFirst()
            dataSent += UInt64(head.count - (head[0] & 0x80 != 0 ? 4 : 2))
            if data.isEmpty { clearReleased() } else { releasedWritten = true }
        }
        return true
    }

    mutating func next() -> [UInt8]? {
        guard let fragment = offer() else { return nil }
        let committed = commit(fragment)
        XCTAssertTrue(committed)
        return fragment
    }

    mutating func clearReleased() {
        releasedAt = nil
        releasedLength = 0
        releasedWritten = false
    }

    mutating func fail(_ error: BLEFlowError) -> BLEFlowError {
        failure = error
        pending.removeAll()
        stalled = false
        data.removeAll()
        clearReleased()
        return error
    }

    mutating func raise(_ limit: UInt64) -> BLEFlowInbound? {
        guard limit > creditLimit else { return nil }
        creditLimit = limit
        grantsReceived += 1
        return .creditGranted
    }

    /// A one-fragment control message of `count` bytes carrying a plaintext grant.
    mutating func receivePlaintextGrant(_ limit: UInt64, count: Int) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        controlReceived += UInt64(count)
        guard !sealed else { throw fail(.plaintextCreditRefused) }
        return raise(limit)
    }

    mutating func receiveSealedGrant(_ limit: UInt64) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        guard sealed else { throw fail(.sealedCreditRefused) }
        return raise(limit)
    }

    /// A one-fragment control message of `count` bytes whose kind is unknown.
    mutating func receiveUnknownKind(_ kind: UInt8, count: Int) throws -> BLEFlowInbound? {
        if let failure { throw failure }
        controlReceived += UInt64(count)
        throw fail(.unknownControlKind(kind))
    }

    mutating func cancel() -> Int {
        let dropped = pendingBytes
        pending.removeAll()
        stalled = false
        return dropped
    }

    mutating func cut() -> BLEDataCut {
        guard failure == nil else { return BLEDataCut() }
        var cut = BLEDataCut(droppedUnreleasedBytes: cancel())
        if !data.isEmpty {
            cut.droppedReleasedBytes = releasedLength
            cut.cutMessageInFlight = releasedWritten
            sentTotal -= UInt64(releasedLength)
            data.removeAll()
        }
        clearReleased()
        return cut
    }
}

final class BLESendPathTests: XCTestCase {

    private let widths = [20, 21, 23, 64, 185, 244, 512]

    /// Random traffic through one sending endpoint and the reference: data messages (whole, as
    /// slices, empty, too large), streams, control messages, grants (plaintext and sealed, raising,
    /// repeated and lower, in the wrong mode), `nextFragment()`, `peekFragment()` with commits of
    /// the same fragment, an equal copy, a slice, altered or shortened bytes, a stale fragment or
    /// none, cancels, cuts, write-length changes and an injected failure; every fragment, outcome,
    /// error and figure compared after every step, then a full drain.
    func testSenderMatchesTheReferenceAfterEveryStep() throws {
        for trial in 0..<180 {
            var random = SplitMix64(seed: 0xB5E0_0000 &+ UInt64(trial))
            let write = random.pick(widths)
            let configuration = BLEFlowConfiguration(
                maximumDataMessageLength: 1 + random.below(700), receiveWindow: random.below(3_000),
                sendBufferLimit: random.below(4_000), maximumControlMessageLength: 1 + random.below(200),
                controlQueueLimit: random.below(900))
            let sealed = trial % 3 == 2
            var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: write,
                                           creditMode: sealed ? .sealed : .plaintext)
            var reference = BSPSender(configuration: endpoint.configuration, write: max(20, write), sealed: sealed)
            let maxData = endpoint.configuration.maximumDataMessageLength
            let maxControl = endpoint.configuration.maximumControlMessageLength
            var now: TimeInterval = 0
            var seen: [Data] = []
            for step in 0..<320 {
                let context = "trial \(trial) step \(step)"
                now += Double(random.below(3)) * 0.25
                switch random.below(100) {
                case 0..<18:
                    let size = random.chance(5) ? random.pick([0, maxData + 1]) : 1 + random.below(maxData)
                    let bytes = bspBytes(&random, size)
                    let message = random.chance(50) ? bspSlice(bytes, offset: 1 + random.below(5)) : Data(bytes)
                    let real = bspRun { try endpoint.enqueueData(message, now: now) }
                    let expected = bspRun { try reference.enqueueData(bytes, now: now) }
                    XCTAssertEqual(real, expected, context)
                case 18..<22:
                    let bytes = bspBytes(&random, random.below(endpoint.configuration.sendBufferLimit + 2))
                    let real = bspRun { try endpoint.enqueueDataStream(bspSlice(bytes, offset: 3), now: now) }
                    let expected = bspRun { try reference.enqueueStream(bytes, now: now) }
                    XCTAssertEqual(real, expected, context)
                case 22..<28:
                    let bytes = bspBytes(&random, random.chance(5) ? maxControl + 1 : random.below(maxControl + 1))
                    let real = bspRun { try endpoint.sendControl(Data(bytes)) }
                    let expected = bspRun { try reference.sendControl(bytes) }
                    XCTAssertEqual(real, expected, context)
                case 28..<36:
                    let base = reference.creditLimit
                    let limit = random.chance(20) ? base - min(base, UInt64(random.below(50)))
                                                  : base + UInt64(random.below(2 * maxData + 2))
                    let plaintext = sealed ? random.chance(3) : random.chance(97)
                    let real: Result<BLEFlowInbound?, BLEFlowError>
                    let expected: Result<BLEFlowInbound?, BLEFlowError>
                    if plaintext {
                        let fragment = bspFragments(bspGrant(limit), channel: 0, id: UInt8(step & 0xFF), write: 512)[0]
                        real = bspRun { try endpoint.receive(bspSlice(fragment, offset: 2), now: now) }
                        expected = bspRun { try reference.receivePlaintextGrant(limit, count: fragment.count) }
                    } else {
                        real = bspRun { try endpoint.receiveSealedGrant(Data(bspGrant(limit))) }
                        expected = bspRun { try reference.receiveSealedGrant(limit) }
                    }
                    XCTAssertEqual(real, expected, context)
                case 36..<60:
                    let real = endpoint.nextFragment()
                    XCTAssertEqual(real.map { [UInt8]($0) }, reference.next(), context)
                    if let real { seen.append(real) }
                case 60..<84:
                    let peeked = endpoint.peekFragment()
                    XCTAssertEqual(peeked.map { [UInt8]($0) }, reference.offer(), context)
                    guard let peeked else { break }
                    seen.append(peeked)
                    let bytes = [UInt8](peeked)
                    switch random.below(6) {
                    case 0:
                        XCTAssertEqual(endpoint.commitFragment(peeked), reference.commit(bytes), context)
                    case 1:
                        XCTAssertEqual(endpoint.commitFragment(Data(bytes)), reference.commit(bytes), context)
                    case 2:
                        var altered = bytes
                        let index = random.below(altered.count)
                        altered[index] ^= UInt8(1 << random.below(8))
                        XCTAssertFalse(endpoint.commitFragment(Data(altered)), context)
                        XCTAssertFalse(reference.commit(altered), context)
                        XCTAssertEqual(endpoint.commitFragment(peeked), reference.commit(bytes), context)
                    case 3:
                        let shorter = Array(bytes.dropLast())
                        XCTAssertEqual(endpoint.commitFragment(bspSlice(shorter, offset: 1)), reference.commit(shorter), context)
                    case 4:
                        let again = endpoint.peekFragment()
                        XCTAssertEqual(again.map { [UInt8]($0) }, reference.offer(), context)
                        XCTAssertEqual(again, peeked, context)
                        XCTAssertEqual(endpoint.commitFragment(bspSlice(bytes, offset: 3)), reference.commit(bytes), context)
                    default:
                        break  // the radio refused the write: nothing committed
                    }
                case 84..<88:
                    XCTAssertEqual(endpoint.cancelPendingData(), reference.cancel(), context)
                case 88..<91:
                    XCTAssertEqual(endpoint.cutPendingData(), reference.cut(), context)
                case 91..<94:
                    let length = random.pick([1, 19] + widths)
                    endpoint.updateMaximumWriteLength(length)
                    reference.write = max(20, length)
                case 94:
                    guard random.chance(25) else { break }
                    let fragment = bspFragments([0x55], channel: 0, id: 9, write: 20)[0]
                    let real = bspRun { try endpoint.receive(Data(fragment), now: now) }
                    let expected = bspRun { try reference.receiveUnknownKind(0x55, count: fragment.count) }
                    XCTAssertEqual(real, expected, context)
                default:
                    // A commit with no peek just before: a stale fragment, a copy of one, or junk.
                    let candidate = seen.isEmpty || random.chance(25) ? Data([0x41, 0x00, 0x01]) : random.pick(seen)
                    let bytes = [UInt8](candidate)
                    let offered = random.chance(50) ? candidate : bspSlice(bytes, offset: 2)
                    XCTAssertEqual(endpoint.commitFragment(offered), reference.commit(bytes), context)
                }
                if seen.count > 12 { seen.removeFirst(seen.count - 12) }
                guard BSPFigures(endpoint, now: now) == BSPFigures(reference, now: now) else {
                    XCTFail("\(context): \(BSPFigures(endpoint, now: now)) != \(BSPFigures(reference, now: now))")
                    return
                }
            }
            // Drain: credit for everything pending, then every fragment until none is left.
            let limit = reference.creditLimit + UInt64(reference.pendingBytes)
            let real: Result<BLEFlowInbound?, BLEFlowError>
            let expected: Result<BLEFlowInbound?, BLEFlowError>
            if sealed {
                real = bspRun { try endpoint.receiveSealedGrant(Data(bspGrant(limit))) }
                expected = bspRun { try reference.receiveSealedGrant(limit) }
            } else {
                let fragment = bspFragments(bspGrant(limit), channel: 0, id: 0xEE, write: 512)[0]
                real = bspRun { try endpoint.receive(Data(fragment), now: now) }
                expected = bspRun { try reference.receivePlaintextGrant(limit, count: fragment.count) }
            }
            XCTAssertEqual(real, expected, "trial \(trial) drain grant")
            var drained = 0
            while drained < 100_000 {
                let real = endpoint.nextFragment()
                let expected = reference.next()
                XCTAssertEqual(real.map { [UInt8]($0) }, expected, "trial \(trial) drain \(drained)")
                guard real != nil, expected != nil else { break }
                drained += 1
            }
            XCTAssertEqual(BSPFigures(endpoint, now: now), BSPFigures(reference, now: now), "trial \(trial) drained")
            XCTAssertEqual(endpoint.metrics(now: now).queuedDataBytes, 0, "trial \(trial) drained")
        }
    }

    /// The header counted for each committed data fragment without reading its flags (#50): a
    /// one-fragment message, a cut after a message's first fragment, the next message's first
    /// fragment after the cut, a two-fragment message whose last carries one byte, and a failure
    /// in the middle of a message, after which control still goes out and no data does.
    func testDataPayloadCountsAcrossFirstFragmentsCutsAndFailure() throws {
        let configuration = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 1_000)
        var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 20, creditMode: .plaintext)
        let grant = Data(bspFragments(bspGrant(1_000), channel: 0, id: 0, write: 20)[0])
        XCTAssertEqual(try endpoint.receive(grant, now: 0), .creditGranted)
        // Its own initial grant first: one 14-byte control fragment.
        XCTAssertEqual(endpoint.nextFragment().map { [UInt8]($0) }, bspFragments(bspGrant(1_000), channel: 0, id: 0, write: 20)[0])
        XCTAssertEqual(endpoint.metrics(now: 0).controlBytesSent, 14)

        func sent() -> UInt64 { endpoint.metrics(now: 0).dataBytesSent }
        let fifty = [UInt8](repeating: 7, count: 50)
        XCTAssertTrue(try endpoint.enqueueData(Data(fifty), now: 0))
        XCTAssertEqual(endpoint.nextFragment().map { [UInt8]($0) }, bspFragments(fifty, channel: 1, id: 0, write: 20)[0])
        XCTAssertEqual(sent(), 16)
        XCTAssertEqual(endpoint.cutPendingData(), BLEDataCut(droppedReleasedBytes: 50, cutMessageInFlight: true))
        XCTAssertEqual(endpoint.metrics(now: 0).availableCredit, 1_000)

        let sixteen = [UInt8](repeating: 8, count: 16)
        XCTAssertTrue(try endpoint.enqueueData(Data(sixteen), now: 0))
        XCTAssertEqual(endpoint.nextFragment().map { [UInt8]($0) }, bspFragments(sixteen, channel: 1, id: 1, write: 20)[0])
        XCTAssertEqual(sent(), 32, "a one-fragment message: 4 header bytes")

        let seventeen = [UInt8](repeating: 9, count: 17)
        XCTAssertTrue(try endpoint.enqueueData(Data(seventeen), now: 0))
        let expected = bspFragments(seventeen, channel: 1, id: 2, write: 20)
        XCTAssertEqual(expected.map(\.count), [20, 3])
        let first = try XCTUnwrap(endpoint.peekFragment())
        XCTAssertTrue(endpoint.commitFragment(first))
        XCTAssertEqual(sent(), 48)
        XCTAssertEqual(endpoint.nextFragment().map { [UInt8]($0) }, expected[1])
        XCTAssertEqual(sent(), 49, "a continuation: 2 header bytes")
        XCTAssertNil(endpoint.nextFragment())

        XCTAssertTrue(try endpoint.enqueueData(Data(fifty), now: 0))
        XCTAssertNotNil(endpoint.nextFragment())
        XCTAssertEqual(sent(), 65)
        let unknown = Data(bspFragments([0x55], channel: 0, id: 1, write: 20)[0])
        XCTAssertThrowsError(try endpoint.receive(unknown, now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .unknownControlKind(0x55))
        }
        XCTAssertEqual(endpoint.metrics(now: 0).queuedDataBytes, 0)
        XCTAssertTrue(try endpoint.sendControl(Data([1, 2])))
        XCTAssertEqual(endpoint.nextFragment().map { [UInt8]($0) }, bspFragments([0, 1, 2], channel: 0, id: 1, write: 20)[0])
        XCTAssertNil(endpoint.nextFragment())
        XCTAssertEqual(sent(), 65)
        XCTAssertEqual(endpoint.metrics(now: 0).controlBytesSent, 14 + 7)
    }

    /// `BLEOutbox` against arrays over long interleavings of enqueue and take on both channels
    /// (queues past 32 taken slots, so compaction on push runs, #52), refusals at both bounds,
    /// write-length changes, discards, and message IDs per channel wrapping at 256 (#53).
    func testOutboxMatchesArraysOverLongInterleavings() throws {
        for trial in 0..<6 {
            var random = SplitMix64(seed: 0x0B0C_5000 &+ UInt64(trial))
            var outbox = BLEOutbox(maximumWriteLength: 20, dataByteLimit: 3_000 + 500 * trial, controlByteLimit: 2_500)
            var control: [[UInt8]] = [], data: [[UInt8]] = []
            var controlBytes = 0, dataBytes = 0
            var ids: [UInt8] = [0, 0]
            var write = 20
            var accepted = [0, 0]
            for step in 0..<12_000 {
                let context = "trial \(trial) step \(step)"
                let roll = random.below(100)
                // Phases: mostly filling, then mostly draining, so queues grow past 32 and empty.
                let filling = (step / 700) % 2 == 0
                if roll < (filling ? 60 : 35) {
                    let channel: BLEChannel = random.chance(50) ? .control : .data
                    let bytes = bspBytes(&random, random.below(70))
                    let fragments = bspFragments(bytes, channel: channel.rawValue, id: ids[Int(channel.rawValue)], write: write)
                    let size = fragments.reduce(0) { $0 + $1.count }
                    let queued = channel == .control ? controlBytes : dataBytes
                    let fits = queued + size <= (channel == .control ? outbox.controlByteLimit : outbox.dataByteLimit)
                    let message = random.chance(50) ? Data(bytes) : bspSlice(bytes, offset: 2)
                    let queuedNow = try outbox.enqueue(message, on: channel)
                    XCTAssertEqual(queuedNow, fits, context)
                    if fits {
                        if channel == .control {
                            control += fragments
                            controlBytes += size
                        } else {
                            data += fragments
                            dataBytes += size
                        }
                        ids[Int(channel.rawValue)] &+= 1
                        accepted[Int(channel.rawValue)] += 1
                    }
                } else if roll < 97 {
                    let taken = outbox.next()
                    let expected: [UInt8]? = control.isEmpty ? (data.isEmpty ? nil : data.removeFirst()) : control.removeFirst()
                    XCTAssertEqual(taken.map { [UInt8]($0) }, expected, context)
                    if let expected { if expected[0] & 0x3F == 0 { controlBytes -= expected.count } else { dataBytes -= expected.count } }
                } else if roll < 99 {
                    write = random.pick(widths)
                    outbox.updateMaximumWriteLength(write)
                } else {
                    outbox.discardData()
                    data.removeAll()
                    dataBytes = 0
                }
                XCTAssertEqual(outbox.peek().map { [UInt8]($0) }, control.first ?? data.first, context)
                XCTAssertEqual(outbox.queuedControlBytes, controlBytes, context)
                XCTAssertEqual(outbox.queuedDataBytes, dataBytes, context)
                XCTAssertEqual(outbox.isEmpty, control.isEmpty && data.isEmpty, context)
            }
            // Both channels' IDs wrapped past 255 at least once.
            XCTAssertGreaterThan(accepted[0], 256, "trial \(trial)")
            XCTAssertGreaterThan(accepted[1], 256, "trial \(trial)")
        }
    }
}
