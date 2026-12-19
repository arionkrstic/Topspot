import Foundation
import XCTest
import TopspotCore

// B2.3 / S1.5: BLE credit grants inside the authenticated control session (docs/SECURITY.md
// gap 2). TopspotCore cannot use Noise, so the end-to-end tests below run both flow endpoints
// through `SimulatedSession`, a stand-in for the Noise control and data sessions that models
// only what the flow layer relies on: a sealed message opens only if it is unmodified, in
// order, from the other end, and the first failure latches. It is not cryptography.

private let authConfiguration = BLEFlowConfiguration(maximumDataMessageLength: 300, receiveWindow: 900,
                                                     sendBufferLimit: 2_000, maximumControlMessageLength: 256,
                                                     controlQueueLimit: 4_096, reassemblyTimeout: 10)

private func pattern(_ count: Int, seed: UInt8) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7 &+ Int(seed) &* 13) })
}

private func isPrefix(_ part: Data, of whole: Data) -> Bool {
    part.count <= whole.count && part == whole.prefix(part.count)
}

/// A complete plaintext grant as one fragment, as a radio attacker would write it.
private func grantFragment(_ limit: UInt64, id: UInt8 = 0xEE) throws -> Data {
    try BLEFragmenter.fragments(of: BLECreditGrant(limit: limit).encoded(), channel: .control,
                                messageID: id, maximumWriteLength: 185)[0]
}

private struct HarnessError: Error {}

/// Deterministic SplitMix64, local to these tests.
private struct AuthTestRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }
}

private struct SimulatedSessionError: Error {}

/// Stand-in for a Noise transport session: `[0x03][plaintext][tag:8]`, where the tag covers a
/// shared key, the sender's direction, a per-direction sequence number and the plaintext.
private struct SimulatedSession {
    private let key: UInt64
    private let sendDirection: UInt64
    private let receiveDirection: UInt64
    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64 = 0
    private(set) var failed = false

    static let overhead = 9

    init(key: UInt64, initiator: Bool) {
        self.key = key
        sendDirection = initiator ? 1 : 2
        receiveDirection = initiator ? 2 : 1
    }

    mutating func seal(_ plaintext: Data) -> Data {
        let record = Data([0x03]) + plaintext + Self.tag(key: key, direction: sendDirection,
                                                         sequence: sendSequence, body: plaintext)
        sendSequence += 1
        return record
    }

    mutating func open(_ record: Data) throws -> Data {
        guard !failed else { throw SimulatedSessionError() }
        guard record.count >= Self.overhead, record.first == 0x03 else {
            failed = true
            throw SimulatedSessionError()
        }
        let body = Data(record.dropFirst().dropLast(8))
        let expected = Self.tag(key: key, direction: receiveDirection, sequence: receiveSequence, body: body)
        guard Data(record.suffix(8)) == expected else {
            failed = true
            throw SimulatedSessionError()
        }
        receiveSequence += 1
        return body
    }

    private static func tag(key: UInt64, direction: UInt64, sequence: UInt64, body: Data) -> Data {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        func absorb(_ value: UInt64) {
            for shift in stride(from: 0, to: 64, by: 8) {
                hash = (hash ^ ((value >> UInt64(shift)) & 0xFF)) &* 0x0000_0100_0000_01B3
            }
        }
        absorb(key)
        absorb(direction)
        absorb(sequence)
        absorb(UInt64(body.count))
        for byte in body { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        absorb(key)
        var z = hash
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Data((0..<8).map { UInt8(truncatingIfNeeded: z >> UInt64($0 * 8)) })
    }
}

/// How a run ended early, as the app would see it before resetting the link.
private enum Detection: Equatable {
    /// The flow endpoint failed (framing, credit, or a refused grant).
    case flow(BLEFlowError)
    /// A sealed control message or data record did not open.
    case session
    /// An older build received a sealed grant, which its control codec cannot decode.
    case olderBuildCannotDecode
}

/// One end as the apps drive it: a flow endpoint, a sealed control session and a sealed data
/// session. A modern end starts `awaitingAuthentication` and negotiates from the peer's
/// advert; an older end (`modern == false`) runs plaintext credit from the start, as D12 did.
private struct SimulatedPeer {
    static let advertMarker: UInt8 = 0x61
    static let dataChunk = 200

    var flow: BLEFlowEndpoint
    var control: SimulatedSession
    var data: SimulatedSession
    let modern: Bool
    let outgoing: Data
    /// An older build grants at link start, before authentication completes; its advert follows.
    let advertRound: Int
    var sentOffset = 0
    var delivered = Data()
    var applicationControl: [Data] = []
    var detected: Detection?

    init(modern: Bool, initiator: Bool, writeLength: Int, outgoing: Data) {
        flow = BLEFlowEndpoint(configuration: authConfiguration, maximumWriteLength: writeLength,
                               creditMode: modern ? .awaitingAuthentication : .plaintext)
        control = SimulatedSession(key: 0xC047_8011, initiator: initiator)
        data = SimulatedSession(key: 0xDA7A_5E55, initiator: initiator)
        self.modern = modern
        self.outgoing = outgoing
        advertRound = modern ? 0 : 1
    }

    /// Stand-in for the capability advert: control-codec plaintext (first byte 1) with a flag
    /// for `ControlFeatures.sealedCredit`.
    mutating func queueAdvert() throws {
        let sealed = control.seal(Data([0x01, Self.advertMarker, modern ? 1 : 0]))
        guard try flow.sendControl(sealed) else { throw HarnessError() }
    }

    mutating func sendApplicationControl(_ plaintext: Data) throws {
        let sealed = control.seal(plaintext)
        guard try flow.sendControl(sealed) else { throw HarnessError() }
    }

    /// What `ControlCentral`/`ControlPeripheral` do before each offer: seal the owed grant.
    mutating func stageSealedGrant() throws {
        guard modern, let grant = flow.sealedGrantDue() else { return }
        let sealed = control.seal(grant.encoded())
        try flow.queueSealedGrant(grant, sealed: sealed)
    }

    /// Seals data records only when the send buffer can take them, so no sequence is skipped.
    mutating func queueData(now: TimeInterval) throws {
        while sentOffset < outgoing.count {
            let end = min(sentOffset + Self.dataChunk, outgoing.count)
            guard flow.freeSendBufferBytes >= end - sentOffset + SimulatedSession.overhead else { return }
            let record = data.seal(outgoing.subdata(in: sentOffset..<end))
            guard try flow.enqueueData(record, now: now) else { throw HarnessError() }
            sentOffset = end
        }
    }

    /// What the apps do with a received fragment.
    mutating func receive(_ fragment: Data, now: TimeInterval) {
        guard detected == nil else { return }
        do {
            switch try flow.receive(fragment, now: now) {
            case .control(let sealed)?:
                let plaintext = try control.open(sealed)
                let bytes = [UInt8](plaintext)
                if BLECreditGrant.isGrant(plaintext) {
                    guard modern else {
                        detected = .olderBuildCannotDecode
                        return
                    }
                    _ = try flow.receiveSealedGrant(plaintext)
                } else if bytes.count == 3, bytes[0] == 0x01, bytes[1] == Self.advertMarker {
                    if modern { _ = try flow.negotiateCredit(sealed: bytes[2] == 1) }
                } else {
                    applicationControl.append(plaintext)
                }
            case .dataAvailable?:
                while let record = flow.readData() {
                    let plaintext = try data.open(record)
                    delivered.append(plaintext)
                }
            case .creditGranted?, nil:
                break
            }
        } catch let error as BLEFlowError {
            detected = .flow(error)
        } catch {
            detected = .session
        }
    }
}

private enum Direction: Equatable {
    case macToPhone
    case phoneToMac
}

/// Two simulated ends joined by a radio that moves three fragments each way per round. Every
/// fragment passes through `attacker`, which may change, drop, duplicate or add fragments.
private struct SimulatedLink {
    var mac: SimulatedPeer
    var phone: SimulatedPeer
    /// Fragments as delivered, after the attacker.
    var macToPhone: [Data] = []
    var phoneToMac: [Data] = []
    /// Application control plaintext the Mac sent, in order.
    var controlSent: [Data] = []

    init(macModern: Bool = true, phoneModern: Bool = true, writeLength: Int, bytes: Int = 12_000) {
        mac = SimulatedPeer(modern: macModern, initiator: true, writeLength: writeLength,
                            outgoing: pattern(bytes, seed: 1))
        phone = SimulatedPeer(modern: phoneModern, initiator: false, writeLength: writeLength,
                              outgoing: pattern(bytes, seed: 2))
    }

    var complete: Bool {
        mac.delivered.count == phone.outgoing.count && phone.delivered.count == mac.outgoing.count
    }

    var detected: Bool { mac.detected != nil || phone.detected != nil }

    /// Runs until both streams have arrived, either end detects a failure (the apps would then
    /// reset the link), or `maximumRounds` pass (a stall). Checks memory bounds every round.
    mutating func run(maximumRounds: Int = 20_000,
                      attacker: (Direction, Int, Data) -> [Data] = { _, _, fragment in [fragment] }) throws {
        var macIndex = 0
        var phoneIndex = 0
        for round in 0..<maximumRounds {
            if complete || detected { return }
            let now = TimeInterval(round) * 0.01
            if round == mac.advertRound { try mac.queueAdvert() }
            if round == phone.advertRound { try phone.queueAdvert() }
            if round % 25 == 24 {
                let plaintext = Data([0x01, UInt8(truncatingIfNeeded: round / 25)])
                try mac.sendApplicationControl(plaintext)
                controlSent.append(plaintext)
            }
            try mac.stageSealedGrant()
            try phone.stageSealedGrant()
            try mac.queueData(now: now)
            try phone.queueData(now: now)
            for _ in 0..<3 {
                if let fragment = mac.flow.nextFragment() {
                    for delivered in attacker(.macToPhone, macIndex, fragment) {
                        macToPhone.append(delivered)
                        phone.receive(delivered, now: now)
                    }
                    macIndex += 1
                }
                if let fragment = phone.flow.nextFragment() {
                    for delivered in attacker(.phoneToMac, phoneIndex, fragment) {
                        phoneToMac.append(delivered)
                        mac.receive(delivered, now: now)
                    }
                    phoneIndex += 1
                }
            }
            for peer in [mac, phone] {
                let metrics = peer.flow.metrics(now: now)
                XCTAssertLessThanOrEqual(metrics.unreadDataBytes, authConfiguration.receiveWindow, "round \(round)")
                XCTAssertLessThanOrEqual(metrics.queuedDataBytes,
                                         authConfiguration.sendBufferLimit + 2 * authConfiguration.maximumDataMessageLength,
                                         "round \(round)")
            }
        }
    }
}

/// Every complete control message in `fragments`, as a receiver's reassembler would see them.
private func controlMessages(_ fragments: [Data]) throws -> [Data] {
    var reassembler = BLEReassembler(maximumMessageLength: BLEFragmenter.maximumMessageLength, maximumAge: .infinity)
    var messages: [Data] = []
    for fragment in fragments {
        if case (.control, let message)? = try reassembler.accept(fragment, now: 0) { messages.append(message) }
    }
    return messages
}

final class BLEFlowAuthTests: XCTestCase {
    private let configuration = authConfiguration

    private func dataFragment(_ count: Int) throws -> Data {
        try BLEFragmenter.fragments(of: pattern(count, seed: 9), channel: .data, messageID: 0, maximumWriteLength: 185)[0]
    }

    // MARK: Negotiation and refusal, one endpoint

    func testSealedCreditIsAdvertisedAndKeptFromOlderDecoders() throws {
        XCTAssertEqual(ControlFeatures.sealedCredit.rawValue, 1 << 2)
        XCTAssertTrue(ControlFeatures.supported.contains(.sealedCredit))
        XCTAssertTrue(CapabilityAdvert(dataTransports: []).features.contains(.sealedCredit))
        let grant = BLECreditGrant(limit: 42).encoded()
        XCTAssertTrue(BLECreditGrant.isGrant(grant))
        XCTAssertFalse(BLECreditGrant.isGrant(try ControlCodec.encode(.goodbye)))
        XCTAssertFalse(BLECreditGrant.isGrant(Data()))
        // Why it is gated on the feature: a build without it fails its control link on a sealed grant.
        XCTAssertThrowsError(try ControlCodec.decode(grant)) {
            XCTAssertEqual($0 as? ControlCodecError, .unsupportedVersion(BLEControlKind.credit))
        }
    }

    func testNoCreditMovesBeforeAuthentication() throws {
        var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertEqual(endpoint.creditMode, .awaitingAuthentication, "as the BLE adapters create it")
        XCTAssertNil(endpoint.nextFragment(), "no grant is offered before authentication")
        XCTAssertNil(endpoint.sealedGrantDue())
        XCTAssertTrue(try endpoint.enqueueData(pattern(50, seed: 3), now: 0))
        XCTAssertNil(endpoint.nextFragment(), "no data leaves without credit")
        XCTAssertTrue(endpoint.metrics(now: 0).isCreditStalled)

        // Grants from before authentication are held, never applied: an older peer's or a forgery.
        XCTAssertNil(try endpoint.receive(grantFragment(1 << 40), now: 0))
        XCTAssertNil(try endpoint.receiveSealedGrant(BLECreditGrant(limit: 1 << 30).encoded()))
        XCTAssertNil(endpoint.nextFragment())
        let metrics = endpoint.metrics(now: 0)
        XCTAssertEqual(metrics.availableCredit, 0)
        XCTAssertEqual(metrics.grantsSent, 0)
        XCTAssertEqual(metrics.grantsReceived, 0)
        XCTAssertEqual(metrics.dataBytesSent, 0)

        // The peer has been granted nothing, so any data it sends is past its credit.
        XCTAssertThrowsError(try endpoint.receive(dataFragment(10), now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .creditExceeded(received: 10, limit: 0))
        }
    }

    /// D1.5: the initializer's default is the secure mode, so a caller that forgets to name a
    /// mode gets no credit before authentication, and `reset()` keeps it there.
    func testDefaultCreditModeAwaitsAuthentication() throws {
        var endpoint = BLEFlowEndpoint(maximumWriteLength: 185)
        XCTAssertEqual(endpoint.creditMode, .awaitingAuthentication)
        XCTAssertNil(endpoint.nextFragment(), "no plaintext grant is offered by default")
        XCTAssertNil(try endpoint.receive(grantFragment(1 << 40), now: 0), "a plaintext grant is held, not applied")
        XCTAssertEqual(endpoint.metrics(now: 0).availableCredit, 0)
        endpoint.reset()
        XCTAssertEqual(endpoint.creditMode, .awaitingAuthentication)
        XCTAssertNil(endpoint.nextFragment())

        let plaintext = BLEFlowEndpoint(maximumWriteLength: 185, creditMode: .plaintext)
        XCTAssertEqual(plaintext.creditMode, .plaintext, "D12 behaviour only when asked for by name")
    }

    func testHeldGrantsCountOnlyAsNegotiationAllows() throws {
        // An older peer's initial plaintext grant arrives before its advert and counts under
        // plaintext credit; this end then grants in plaintext too.
        var legacy = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try legacy.receive(grantFragment(500, id: 0), now: 0))
        XCTAssertNil(try legacy.receive(grantFragment(300, id: 1), now: 0))
        XCTAssertEqual(try legacy.negotiateCredit(sealed: false), .creditGranted)
        XCTAssertEqual(legacy.creditMode, .plaintext)
        XCTAssertEqual(legacy.metrics(now: 0).availableCredit, 500, "the highest held grant")
        let offered = try XCTUnwrap(legacy.nextFragment())
        XCTAssertEqual(Data(offered.dropFirst(BLEFragmenter.firstHeaderLength)),
                       BLECreditGrant(limit: UInt64(configuration.receiveWindow)).encoded())

        // Under sealed credit a held sealed grant counts and a held plaintext one, possibly
        // forged, is dropped.
        var modern = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try modern.receive(grantFragment(UInt64.max), now: 0))
        XCTAssertNil(try modern.receiveSealedGrant(BLECreditGrant(limit: 700).encoded()))
        XCTAssertEqual(try modern.negotiateCredit(sealed: true), .creditGranted)
        XCTAssertEqual(modern.metrics(now: 0).availableCredit, 700)

        var forgedOnly = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try forgedOnly.receive(grantFragment(UInt64.max), now: 0))
        XCTAssertNil(try forgedOnly.negotiateCredit(sealed: true))
        XCTAssertEqual(forgedOnly.metrics(now: 0).availableCredit, 0, "a grant forged before authentication is dropped")

        // A peer that sealed a grant but advertised no sealed credit contradicts itself.
        var contradictory = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try contradictory.receiveSealedGrant(BLECreditGrant(limit: 700).encoded()))
        XCTAssertThrowsError(try contradictory.negotiateCredit(sealed: false)) {
            XCTAssertEqual($0 as? BLEFlowError, .sealedCreditRefused)
        }
        XCTAssertEqual(contradictory.failure, .sealedCreditRefused)
    }

    func testPlaintextGrantIsRefusedOnceSealedCreditIsNegotiated() throws {
        var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try endpoint.negotiateCredit(sealed: true))
        XCTAssertNil(endpoint.nextFragment(), "sealed credit never puts a grant on the radio in plaintext")
        XCTAssertEqual(try endpoint.receiveSealedGrant(BLECreditGrant(limit: 400).encoded()), .creditGranted)

        // A later advert cannot downgrade the link.
        XCTAssertNil(try endpoint.negotiateCredit(sealed: false))
        XCTAssertEqual(endpoint.creditMode, .sealed)

        // A plaintext grant from the radio is forged: it raises nothing and fails the endpoint.
        XCTAssertThrowsError(try endpoint.receive(grantFragment(UInt64.max), now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .plaintextCreditRefused)
        }
        XCTAssertEqual(endpoint.failure, .plaintextCreditRefused)
        XCTAssertEqual(endpoint.metrics(now: 0).availableCredit, 400)
        XCTAssertEqual(endpoint.freeSendBufferBytes, 0, "data stops until both ends reset")

        endpoint.reset()
        XCTAssertNil(endpoint.failure)
        XCTAssertEqual(endpoint.creditMode, .awaitingAuthentication, "a reset link negotiates again")
        XCTAssertEqual(endpoint.metrics(now: 0).availableCredit, 0)
    }

    func testSealedGrantIsRefusedUnderPlaintextCredit() throws {
        var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try endpoint.negotiateCredit(sealed: false))
        XCTAssertNil(endpoint.sealedGrantDue(), "plaintext credit never seals")
        XCTAssertNotNil(endpoint.nextFragment(), "it grants in plaintext, as an older peer expects")
        XCTAssertThrowsError(try endpoint.receiveSealedGrant(BLECreditGrant(limit: 10).encoded())) {
            XCTAssertEqual($0 as? BLEFlowError, .sealedCreditRefused)
        }
        XCTAssertEqual(endpoint.failure, .sealedCreditRefused)
    }

    func testReplayedOrStaleSealedGrantIsHarmless() throws {
        var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 185, creditMode: .awaitingAuthentication)
        XCTAssertNil(try endpoint.negotiateCredit(sealed: true))
        let grant = BLECreditGrant(limit: 500).encoded()
        XCTAssertEqual(try endpoint.receiveSealedGrant(grant), .creditGranted)
        XCTAssertNil(try endpoint.receiveSealedGrant(grant), "a repeated grant raises nothing")
        XCTAssertNil(try endpoint.receiveSealedGrant(BLECreditGrant(limit: 300).encoded()), "nor does a stale one")
        var metrics = endpoint.metrics(now: 0)
        XCTAssertEqual(metrics.availableCredit, 500)
        XCTAssertEqual(metrics.grantsReceived, 1)
        XCTAssertNil(endpoint.failure)

        // A malformed grant inside the session still fails the endpoint.
        XCTAssertThrowsError(try endpoint.receiveSealedGrant(Data([BLEControlKind.credit, 1, 0]))) {
            XCTAssertEqual($0 as? BLEFlowError, .malformedCreditMessage)
        }
        metrics = endpoint.metrics(now: 0)
        XCTAssertEqual(metrics.availableCredit, 500)
    }

    func testSealedGrantIsQueuedOnlyWithRoomAndInTurn() throws {
        let tight = BLEFlowConfiguration(maximumDataMessageLength: 100, receiveWindow: 300, sendBufferLimit: 1_000,
                                         maximumControlMessageLength: 100, controlQueueLimit: 1)
        var endpoint = BLEFlowEndpoint(configuration: tight, maximumWriteLength: 20, creditMode: .awaitingAuthentication)
        XCTAssertNil(try endpoint.negotiateCredit(sealed: true))
        while try endpoint.sendControl(Data([0x42])) {}
        XCTAssertNil(endpoint.sealedGrantDue(), "no room: nothing is sealed, so no session nonce is spent")

        while endpoint.nextFragment() != nil {}
        let grant = try XCTUnwrap(endpoint.sealedGrantDue())
        XCTAssertEqual(grant.limit, 300)
        let sealed = Data(repeating: 1, count: 27)
        try endpoint.queueSealedGrant(grant, sealed: sealed)
        XCTAssertEqual(endpoint.metrics(now: 0).grantsSent, 1)
        XCTAssertNil(endpoint.sealedGrantDue(), "nothing more is owed")

        // It leaves as an application control message, ahead of data.
        XCTAssertTrue(try endpoint.enqueueData(pattern(10, seed: 4), now: 0))
        var reassembler = BLEReassembler()
        var control: [Data] = []
        while let fragment = endpoint.nextFragment() {
            XCTAssertEqual(fragment[fragment.startIndex] & 0x3F, BLEChannel.control.rawValue, "no data without credit")
            if case (.control, let message)? = try reassembler.accept(fragment, now: 0) { control.append(message) }
        }
        XCTAssertEqual(control, [Data([BLEControlKind.application]) + sealed])

        // The same grant again is out of turn: the session would be out of step, so the flow fails.
        XCTAssertThrowsError(try endpoint.queueSealedGrant(grant, sealed: sealed)) {
            XCTAssertEqual($0 as? BLEFlowError, .sealedCreditRefused)
        }
        XCTAssertEqual(endpoint.failure, .sealedCreditRefused)

        var oversized = BLEFlowEndpoint(configuration: tight, maximumWriteLength: 20, creditMode: .awaitingAuthentication)
        XCTAssertNil(try oversized.negotiateCredit(sealed: true))
        let due = try XCTUnwrap(oversized.sealedGrantDue())
        XCTAssertThrowsError(try oversized.queueSealedGrant(due, sealed: Data(count: BLECreditGrant.maximumSealedLength + 1))) {
            XCTAssertEqual($0 as? BLEFlowError, .sealedCreditTooLarge(BLECreditGrant.maximumSealedLength + 1))
        }
        XCTAssertNotNil(oversized.failure)
    }

    // MARK: End to end through the simulated sessions

    func testSealedCreditCarriesBothStreamsWithFragmentation() throws {
        for writeLength in [20, 185] {
            var link = SimulatedLink(writeLength: writeLength)
            try link.run()
            XCTAssertFalse(link.detected, "write length \(writeLength): \(String(describing: link.mac.detected)) \(String(describing: link.phone.detected))")
            XCTAssertEqual(link.phone.delivered, link.mac.outgoing, "write length \(writeLength)")
            XCTAssertEqual(link.mac.delivered, link.phone.outgoing, "write length \(writeLength)")
            XCTAssertEqual(link.mac.flow.creditMode, .sealed)
            XCTAssertEqual(link.phone.flow.creditMode, .sealed)
            XCTAssertGreaterThan(link.mac.flow.metrics(now: 0).grantsReceived, 10, "a 900-byte window refilled many times")
            XCTAssertGreaterThan(link.phone.flow.metrics(now: 0).grantsReceived, 10)

            // Control interleaved with data and arrived intact and in order.
            XCTAssertFalse(link.phone.applicationControl.isEmpty)
            XCTAssertEqual(link.phone.applicationControl, Array(link.controlSent.prefix(link.phone.applicationControl.count)))

            // Nothing on the radio was a plaintext grant: every control message was an
            // application message carrying a sealed record.
            for (name, fragments) in [("Mac to iPhone", link.macToPhone), ("iPhone to Mac", link.phoneToMac)] {
                let messages = try controlMessages(fragments)
                XCTAssertFalse(messages.isEmpty)
                for message in messages {
                    XCTAssertEqual(message.first, BLEControlKind.application, "\(name) at write length \(writeLength)")
                }
            }
        }
    }

    func testOlderPeerStillWorksWithPlaintextCredit() throws {
        for (macModern, phoneModern) in [(true, false), (false, true)] {
            var link = SimulatedLink(macModern: macModern, phoneModern: phoneModern, writeLength: 185)
            try link.run()
            XCTAssertFalse(link.detected, "modern Mac \(macModern)")
            XCTAssertEqual(link.phone.delivered, link.mac.outgoing, "modern Mac \(macModern)")
            XCTAssertEqual(link.mac.delivered, link.phone.outgoing, "modern Mac \(macModern)")
            XCTAssertEqual(link.mac.flow.creditMode, .plaintext)
            XCTAssertEqual(link.phone.flow.creditMode, .plaintext)
            for fragments in [link.macToPhone, link.phoneToMac] {
                XCTAssertTrue(try controlMessages(fragments).contains { $0.first == BLEControlKind.credit },
                              "grants travel in plaintext, as the older peer expects")
            }
        }
    }

    func testForgedGrantOnTheRadioIsRefusedAfterNegotiation() throws {
        var link = SimulatedLink(writeLength: 185)
        let forged = try grantFragment(UInt64.max)
        var injected = false
        try link.run { direction, index, fragment in
            guard direction == .phoneToMac, index == 40 else { return [fragment] }
            injected = true
            return [forged, fragment]
        }
        XCTAssertTrue(injected)
        XCTAssertEqual(link.mac.detected, .flow(.plaintextCreditRefused), "refused, not applied")
        XCTAssertNil(link.phone.detected, "the iPhone never saw an overrun")
        XCTAssertLessThanOrEqual(link.mac.flow.metrics(now: 0).availableCredit, UInt64(configuration.receiveWindow))
        XCTAssertTrue(isPrefix(link.mac.delivered, of: link.phone.outgoing))
        XCTAssertTrue(isPrefix(link.phone.delivered, of: link.mac.outgoing))
    }

    func testForgedGrantBeforeAuthenticationIsDropped() throws {
        var link = SimulatedLink(writeLength: 185)
        let forged = try grantFragment(UInt64.max)
        try link.run { direction, index, fragment in
            // Ahead of the iPhone's advert: the Mac has not negotiated yet and holds it.
            guard direction == .phoneToMac, index == 0 else { return [fragment] }
            return [forged, fragment]
        }
        // Had the forged grant counted, the Mac would have overrun the iPhone's window.
        XCTAssertFalse(link.detected, "\(String(describing: link.mac.detected)) \(String(describing: link.phone.detected))")
        XCTAssertEqual(link.phone.delivered, link.mac.outgoing)
        XCTAssertEqual(link.mac.delivered, link.phone.outgoing)
    }

    func testDowngradeOfTheAdvertIsDetected() throws {
        // Flipping the sealed-credit flag inside the iPhone's sealed advert.
        var flipped = SimulatedLink(writeLength: 185)
        try flipped.run { direction, index, fragment in
            guard direction == .phoneToMac, index == 0 else { return [fragment] }
            var bytes = [UInt8](fragment)
            // [header:4][application:1][sealed envelope:1][1][marker][flag] ...
            bytes[8] ^= 1
            return [Data(bytes)]
        }
        XCTAssertEqual(flipped.mac.detected, .session)
        XCTAssertEqual(flipped.mac.flow.creditMode, .awaitingAuthentication)
        XCTAssertTrue(flipped.mac.delivered.isEmpty)
        XCTAssertTrue(flipped.phone.delivered.isEmpty, "no data moved without negotiated credit")

        // Dropping the advert: the next sealed message is out of sequence.
        var dropped = SimulatedLink(writeLength: 185)
        try dropped.run { direction, index, fragment in
            direction == .phoneToMac && index == 0 ? [] : [fragment]
        }
        XCTAssertEqual(dropped.mac.detected, .session)
        XCTAssertEqual(dropped.mac.flow.creditMode, .awaitingAuthentication)
        XCTAssertTrue(dropped.phone.delivered.isEmpty)
    }

    func testReplayedSealedGrantOnTheRadioIsDetected() throws {
        var link = SimulatedLink(writeLength: 185)
        // A one-fragment sealed grant: header, application kind, then the 19-byte simulated record.
        let grantFragmentLength = BLEFragmenter.firstHeaderLength + 1 + BLECreditGrant.encodedLength + SimulatedSession.overhead
        var recorded: Data?
        var replayAt: Int?
        var replayed = false
        try link.run { direction, index, fragment in
            guard direction == .phoneToMac else { return [fragment] }
            if recorded == nil, fragment.count == grantFragmentLength, fragment.first == 0xC0 {
                recorded = fragment
                replayAt = index + 10
            }
            if index == replayAt, let recorded {
                replayed = true
                return [fragment, recorded]
            }
            return [fragment]
        }
        XCTAssertTrue(replayed)
        XCTAssertEqual(link.mac.detected, .session, "the replayed record is out of sequence")
        XCTAssertLessThanOrEqual(link.mac.flow.metrics(now: 0).availableCredit, UInt64(configuration.receiveWindow))
        XCTAssertTrue(isPrefix(link.mac.delivered, of: link.phone.outgoing))
    }

    /// Fragments below encryption carry no authentication. Whatever is done to one, the
    /// outcome is a detected failure, a stall (as jamming would cause), or no effect; never
    /// bytes or control the peer did not send, never credit from a forged grant, and never a
    /// buffer past its bound (checked every round by `SimulatedLink.run`).
    func testTamperedFragmentsFailDetectablyNeverSilently() throws {
        var random = AuthTestRandom(seed: 0x7A3B_E5C1)
        var detections = 0
        var tamperedRuns = 0
        for trial in 0..<64 {
            let writeLength = trial % 2 == 0 ? 20 : 185
            let kind = trial % 8
            let target = random.below(120)
            let direction: Direction = random.below(2) == 0 ? .macToPhone : .phoneToMac
            let seed = random.next()
            var noiseBytes = [UInt8]()
            for _ in 0..<(2 + random.below(30)) { noiseBytes.append(UInt8(truncatingIfNeeded: random.next())) }
            let forged = try grantFragment(UInt64.max)
            let forgedData = try BLEFragmenter.fragments(of: Data(repeating: 0x5A, count: 40), channel: .data,
                                                         messageID: 0x77, maximumWriteLength: 185)[0]
            var recorded: [Data] = []
            var tampered = false
            var link = SimulatedLink(writeLength: writeLength, bytes: 3_000)
            try link.run(maximumRounds: 3_000) { dir, index, fragment in
                guard dir == direction else { return [fragment] }
                recorded.append(fragment)
                guard index == target else { return [fragment] }
                tampered = true
                var bytes = [UInt8](fragment)
                switch kind {
                case 0:  // flip one bit
                    let at = Int(seed % UInt64(bytes.count))
                    bytes[at] ^= UInt8(1) << UInt8((seed >> 16) % 8)
                    return [Data(bytes)]
                case 1:  // drop
                    return []
                case 2:  // duplicate
                    return [fragment, fragment]
                case 3:  // replay an earlier fragment
                    return [fragment, recorded[Int(seed % UInt64(recorded.count))]]
                case 4:  // forged plaintext grant
                    return [forged, fragment]
                case 5:  // random bytes
                    return [Data(noiseBytes), fragment]
                case 6:  // truncate
                    return [Data(bytes.prefix(max(2, bytes.count / 2)))]
                default:  // forged data message
                    return [forgedData, fragment]
                }
            }
            let label = "trial \(trial) kind \(kind) target \(target)"
            // Never silent acceptance: what each app received is a prefix of what the other sent.
            XCTAssertTrue(isPrefix(link.mac.delivered, of: link.phone.outgoing), label)
            XCTAssertTrue(isPrefix(link.phone.delivered, of: link.mac.outgoing), label)
            XCTAssertEqual(link.phone.applicationControl,
                           Array(link.controlSent.prefix(link.phone.applicationControl.count)), label)
            // A forged grant never counts: there is never an overrun.
            for detection in [link.mac.detected, link.phone.detected] {
                if case .flow(.creditExceeded(_, _))? = detection, kind == 4 { XCTFail("\(label): forged grant applied") }
                XCTAssertNotEqual(detection, .olderBuildCannotDecode, label)
            }
            if tampered { tamperedRuns += 1 }
            if link.detected {
                detections += 1
            } else if !tampered {
                XCTAssertTrue(link.complete, "\(label): an untouched run completes")
            }
        }
        XCTAssertGreaterThan(tamperedRuns, 0)
        XCTAssertGreaterThan(detections, 0)
    }
}
