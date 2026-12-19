import Foundation
import TopspotCore
import TopspotSecurity
import XCTest

/// One device's end of a BLE data link for `BLEDataPathTests`: its `BluetoothDataChannel`, whose
/// `write` queues each sealed chunk on the end's `BLEFlowEndpoint` as the apps' `BLELinkCore.send(_:on:
/// .data)` does (all or nothing, false when the send buffer is full), and, under sealed credit, the
/// control session that seals this end's grants and opens the peer's. Received data messages go
/// straight into the channel, as `BLELinkCore.deliverData` and the apps do.
private final class BLEDataPathEnd {
    var flow: BLEFlowEndpoint
    private(set) var channel: BluetoothDataChannel!
    private let seal: ((Data) throws -> Data)?
    private let open: ((Data) throws -> Data?)?
    /// Records this end's channel returned, in order.
    private(set) var records: [Data] = []
    /// Reads that reported the session becoming ready.
    private(set) var readyEvents = 0
    /// Chunks the flow refused (send buffer full), each retry counted.
    private(set) var refusedWrites = 0

    init(writeLength: Int, seal: ((Data) throws -> Data)?, open: ((Data) throws -> Data?)?) {
        flow = BLEFlowEndpoint(maximumWriteLength: writeLength, creditMode: seal == nil ? .plaintext : .sealed)
        self.seal = seal
        self.open = open
    }

    func attach(_ session: SecureStreamSession) {
        channel = BluetoothDataChannel(session: session) { [unowned self] chunk in
            let taken = (try? self.flow.enqueueDataStream(chunk, now: 0)) == true
            if !taken { self.refusedWrites += 1 }
            return taken
        }
    }

    /// The next fragment for the radio, as `BLELinkCore.pump`: an owed sealed grant first, then
    /// `peekFragment()` and `commitFragment(_:)`.
    func offer() throws -> Data? {
        if let seal, let grant = flow.sealedGrantDue() {
            let sealed = try seal(grant.encoded())
            try flow.queueSealedGrant(grant, sealed: sealed)
        }
        guard let fragment = flow.peekFragment() else { return nil }
        XCTAssertTrue(flow.commitFragment(fragment))
        return fragment
    }

    func receive(_ fragment: Data) throws {
        switch try flow.receive(fragment, now: 0) {
        case .control(let message)?:
            guard let open, let plaintext = try open(message), BLECreditGrant.isGrant(plaintext) else {
                return XCTFail("unexpected control message")
            }
            _ = try flow.receiveSealedGrant(plaintext)
        case .dataAvailable?:
            while let message = flow.readData() {
                let inbound = try channel.receive(message)
                records += inbound.records
                if inbound.becameEstablished { readyEvents += 1 }
            }
        default:
            break
        }
    }

    /// `drain()` while the backlog holds chunks, as the apps' `onDataSpace`; true if it moved.
    func retryBacklog() -> Bool {
        let before = channel.backlogBytes
        guard before > 0 else { return false }
        channel.drain()
        return channel.backlogBytes != before
    }
}

/// The whole sealed BLE data path (EFFICIENCY.md, End-to-end BLE data): a client and a gateway
/// `BluetoothDataChannel` over a real `BLEFlowEndpoint` pair, handshake included, with plaintext and
/// sealed credit. Every delivered record is compared with what was sent, in order.
final class BLEDataPathTests: XCTestCase {
    private let sessionHash = Data(repeating: 0x5D, count: 32)
    /// A sealed chunk's bytes beyond its plaintext, for one record: the 2-byte length and the tag.
    private let chunkOverhead = 18

    private func makeBLEDataPathPair(writeLength: Int, sealedCredit: Bool) throws -> (client: BLEDataPathEnd, gateway: BLEDataPathEnd) {
        let mac = DeviceIdentity(privateKey: repeatedKey(0x51)), phone = DeviceIdentity(privateKey: repeatedKey(0x52))
        let client: BLEDataPathEnd, gateway: BLEDataPathEnd
        if sealedCredit {
            var macControl = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
            var phoneControl = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
            guard case .reply(let reply) = try phoneControl.receive(try macControl.start()) else {
                XCTFail("control handshake gave no reply")
                throw BluetoothDataChannel.Failure.session
            }
            XCTAssertNil(try macControl.receive(reply))
            client = BLEDataPathEnd(writeLength: writeLength, seal: { try macControl.seal($0) },
                                    open: { try macControl.receive($0) })
            gateway = BLEDataPathEnd(writeLength: writeLength, seal: { try phoneControl.seal($0) }, open: { message in
                guard case .control(let opened) = try phoneControl.receive(message) else { return nil }
                return opened
            })
        } else {
            client = BLEDataPathEnd(writeLength: writeLength, seal: nil, open: nil)
            gateway = BLEDataPathEnd(writeLength: writeLength, seal: nil, open: nil)
        }
        client.attach(try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: sessionHash,
                                              transport: .bluetooth, ephemeral: repeatedKey(0x53)))
        gateway.attach(try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: sessionHash,
                                               armed: .bluetooth, ephemeral: repeatedKey(0x54)))
        client.channel.drain()  // as the apps do once the channel is stored
        gateway.channel.drain()
        try settleBLEDataPath(client, gateway)
        XCTAssertTrue(client.channel.isEstablished)
        XCTAssertTrue(gateway.channel.isEstablished)
        XCTAssertEqual(client.readyEvents, 1)
        XCTAssertEqual(gateway.readyEvents, 1)
        XCTAssertTrue(client.records.isEmpty)
        XCTAssertTrue(gateway.records.isEmpty)
        return (client, gateway)
    }

    /// Moves fragments both ways, one from each end in turn, until nothing moves or `budget`
    /// fragments have moved. Returns the fragments moved.
    @discardableResult
    private func settleBLEDataPath(_ client: BLEDataPathEnd, _ gateway: BLEDataPathEnd, budget: Int = .max) throws -> Int {
        var moved = 0
        var progress = true
        while progress, moved < budget {
            progress = false
            if let fragment = try client.offer() {
                try gateway.receive(fragment)
                moved += 1
                progress = true
            }
            if moved < budget, let fragment = try gateway.offer() {
                try client.receive(fragment)
                moved += 1
                progress = true
            }
            if client.retryBacklog() { progress = true }
            if gateway.retryBacklog() { progress = true }
        }
        return moved
    }

    /// A distinct plaintext of `count` bytes for message `index` in direction `direction`.
    private func bleDataPathMessage(_ index: Int, count: Int, direction: UInt8) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ index &* 101 &+ Int(direction) &* 57) })
    }

    func testManySizesArriveInOrderBothWaysWithCredit() throws {
        let sizes = [1, 2, 17, 18, 255, 1024, 4077, 4078, 4079, 4096, 8192, 16384, SealedRecordCodec.maximumPlaintext]
        for sealedCredit in [true, false] {
            for writeLength in [20, 23, 185, 512] {
                let context = "w=\(writeLength), \(sealedCredit ? "sealed" : "plaintext") credit"
                let (client, gateway) = try makeBLEDataPathPair(writeLength: writeLength, sealedCredit: sealedCredit)
                var random = SplitMix64(seed: UInt64(writeLength) &* 2 &+ (sealedCredit ? 1 : 0))
                var up: [Data] = [], down: [Data] = []
                func send(up isUp: Bool, count: Int) throws {
                    let message = bleDataPathMessage(isUp ? up.count : down.count, count: count, direction: isUp ? 1 : 2)
                    if isUp { try client.channel.send(message); up.append(message) }
                    else { try gateway.channel.send(message); down.append(message) }
                }
                // Every listed size once each way, in a burst: the flows' send buffers fill and the
                // rest waits in the channels' backlogs.
                for size in sizes {
                    try send(up: true, count: size)
                    try send(up: false, count: size)
                }
                // Then random sizes, partly pumped, write lengths changing as a renegotiated MTU would.
                for step in 0..<60 {
                    let size = random.below(4) == 0 ? sizes[random.below(sizes.count)] : 1 + random.below(5_000)
                    try send(up: random.below(3) != 0, count: size)
                    try settleBLEDataPath(client, gateway, budget: random.below(400))
                    if step % 17 == 16 {
                        client.flow.updateMaximumWriteLength(20 + random.below(493))
                        gateway.flow.updateMaximumWriteLength(20 + random.below(493))
                    }
                }
                try settleBLEDataPath(client, gateway)

                XCTAssertEqual(gateway.records.count, up.count, context)
                XCTAssertTrue(gateway.records == up, "\(context): upload delivered as sent, in order")
                XCTAssertEqual(client.records.count, down.count, context)
                XCTAssertTrue(client.records == down, "\(context): download delivered as sent, in order")
                XCTAssertGreaterThan(client.refusedWrites, 0, "\(context): the client's backlog was used")
                XCTAssertGreaterThan(gateway.refusedWrites, 0, "\(context): the gateway's backlog was used")
                for end in [client, gateway] {
                    XCTAssertEqual(end.channel.backlogBytes, 0, context)
                    XCTAssertTrue(end.channel.isOpen, context)
                    XCTAssertNil(end.flow.failure, context)
                    XCTAssertEqual(end.flow.metrics(now: 0).queuedDataBytes, 0, context)
                    XCTAssertEqual(end.flow.metrics(now: 0).unreadDataBytes, 0, context)
                }
                XCTAssertEqual(client.flow.metrics(now: 0).dataBytesSent, gateway.flow.metrics(now: 0).dataBytesReceived, context)
                XCTAssertEqual(gateway.flow.metrics(now: 0).dataBytesSent, client.flow.metrics(now: 0).dataBytesReceived, context)
                if sealedCredit {
                    XCTAssertGreaterThan(gateway.flow.metrics(now: 0).grantsSent, 1, context)
                    XCTAssertEqual(gateway.flow.creditMode, .sealed, context)
                }
            }
        }
    }

    /// A send past one record's plaintext is split into records by the session, waits whole in the
    /// backlog while the flow's send buffer lacks room for its chunk, and arrives whole. (The apps'
    /// sends are mux frames of at most 16 KiB; a chunk larger than the flow's whole send buffer,
    /// 80 KiB, would never be taken: see EFFICIENCY.md, End-to-end BLE data.)
    func testLargeSendArrivesWholeAsRecords() throws {
        let (client, gateway) = try makeBLEDataPathPair(writeLength: 185, sealedCredit: true)
        let first = bleDataPathMessage(6, count: 20_000, direction: 3)
        let large = bleDataPathMessage(7, count: SealedRecordCodec.maximumPlaintext + 1_000, direction: 3)
        try client.channel.send(first)
        XCTAssertEqual(client.channel.backlogBytes, 0)
        try client.channel.send(large)
        XCTAssertEqual(client.channel.backlogBytes, large.count + 2 * chunkOverhead, "the two-record chunk waits whole")
        try settleBLEDataPath(client, gateway)
        XCTAssertEqual(gateway.records.map(\.count), [20_000, SealedRecordCodec.maximumPlaintext, 1_000])
        XCTAssertEqual(gateway.records.reduce(Data(), +), first + large)
        XCTAssertEqual(client.channel.backlogBytes, 0)
    }

    /// Chunks the flow refuses wait in the channel's backlog, exactly what it did not take, and
    /// go out in order once the link moves.
    func testBacklogHoldsWhatTheFlowRefusesAndDrainsInOrder() throws {
        let (client, gateway) = try makeBLEDataPathPair(writeLength: 185, sealedCredit: true)
        let chunk = 1_024 + chunkOverhead
        let taken = client.flow.configuration.sendBufferLimit / chunk
        var sent: [Data] = []
        for index in 0..<200 {
            let message = bleDataPathMessage(index, count: 1_024, direction: 4)
            try client.channel.send(message)
            sent.append(message)
        }
        XCTAssertEqual(client.channel.backlogBytes, (200 - taken) * chunk)
        XCTAssertEqual(client.flow.metrics(now: 0).queuedDataBytes, taken * chunk)
        try settleBLEDataPath(client, gateway)
        XCTAssertTrue(gateway.records == sent)
        XCTAssertEqual(client.channel.backlogBytes, 0)
    }

    /// Over a real flow the backlog bound is unchanged: the send that takes the backlog past
    /// `backlogLimit` throws `backlogOverflow` once, the backlog is dropped, later sends do nothing,
    /// and the peer receives only what the flow took before, in order.
    func testBacklogOverflowFailsOnceOverFlowPair() throws {
        let (client, gateway) = try makeBLEDataPathPair(writeLength: 185, sealedCredit: true)
        let chunk = 1_024 + chunkOverhead
        let taken = client.flow.configuration.sendBufferLimit / chunk
        let held = BluetoothDataChannel.backlogLimit / chunk  // the next one passes the bound
        var sent: [Data] = []
        for index in 0..<(taken + held) {
            let message = bleDataPathMessage(index, count: 1_024, direction: 5)
            try client.channel.send(message)
            sent.append(message)
            XCTAssertLessThanOrEqual(client.channel.backlogBytes, BluetoothDataChannel.backlogLimit)
        }
        XCTAssertEqual(client.channel.backlogBytes, held * chunk)
        XCTAssertThrowsError(try client.channel.send(bleDataPathMessage(-1, count: 1_024, direction: 5))) {
            XCTAssertEqual($0 as? BluetoothDataChannel.Failure, .backlogOverflow)
        }
        XCTAssertEqual(client.channel.failure, .backlogOverflow)
        XCTAssertFalse(client.channel.isOpen)
        XCTAssertEqual(client.channel.backlogBytes, 0)
        XCTAssertNoThrow(try client.channel.send(Data([1, 2, 3])), "reported once")
        XCTAssertEqual(client.channel.backlogBytes, 0)

        try settleBLEDataPath(client, gateway)
        XCTAssertTrue(gateway.records == Array(sent.prefix(taken)), "only what the flow took arrives, in order")
        XCTAssertEqual(client.flow.metrics(now: 0).queuedDataBytes, 0)
    }
}
