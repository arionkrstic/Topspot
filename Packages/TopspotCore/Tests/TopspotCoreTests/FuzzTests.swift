import Foundation
import XCTest
import TopspotCore

/// SplitMix64 with a fixed seed per test, so every run feeds exactly the same inputs and a
/// failure names a reproducible iteration. Nothing here reads the system random source.
private struct FuzzRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A value in `0..<bound`, or 0 when the bound is not positive.
    mutating func below(_ bound: Int) -> Int {
        guard bound > 0 else { return 0 }
        return Int(next() % UInt64(bound))
    }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }

    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next()) }

    mutating func bytes(_ count: Int) -> Data {
        var data = Data(capacity: max(0, count))
        for _ in 0..<max(0, count) { data.append(byte()) }
        return data
    }

    /// Between zero and `maximum` random bytes.
    mutating func bytes(upTo maximum: Int) -> Data {
        let count = below(maximum + 1)
        return bytes(count)
    }

    mutating func pick(_ corpus: [Data]) -> Data { corpus[below(corpus.count)] }

    /// A mutation of a corpus entry picked at random.
    mutating func mutateAny(_ corpus: [Data]) -> Data {
        let input = pick(corpus)
        return mutate(input, corpus: corpus)
    }

    /// One to four structural mutations of `input`: bit flips, boundary bytes, insertions,
    /// deletions, truncation, duplication and splicing with another corpus entry.
    mutating func mutate(_ input: Data, corpus: [Data]) -> Data {
        var bytes = [UInt8](input)
        let rounds = 1 + below(4)
        for _ in 0..<rounds {
            switch below(8) {
            case 0:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let bit = UInt8(1) << UInt8(below(8))
                    bytes[at] ^= bit
                }
            case 1:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let boundary: [UInt8] = [0x00, 0x01, 0x7F, 0x80, 0xFF]
                    bytes[at] = boundary[below(boundary.count)]
                }
            case 2:
                let at = below(bytes.count + 1)
                let length = 1 + below(16)
                let extra = [UInt8](self.bytes(length))
                bytes.insert(contentsOf: extra, at: at)
            case 3:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(16))
                    bytes.removeSubrange(at..<(at + count))
                }
            case 4:
                let keep = below(bytes.count + 1)
                bytes = Array(bytes.prefix(keep))
            case 5:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(32))
                    let slice = Array(bytes[at..<(at + count)])
                    let target = below(bytes.count + 1)
                    bytes.insert(contentsOf: slice, at: target)
                }
            case 6:
                if !corpus.isEmpty {
                    let other = [UInt8](pick(corpus))
                    let cut = below(bytes.count + 1)
                    let from = below(other.count + 1)
                    bytes = Array(bytes[..<cut]) + Array(other[from...])
                }
            default:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let value = byte()
                    bytes[at] = value
                }
            }
        }
        return Data(bytes)
    }
}

/// Deterministic fuzzing of every TopspotCore decoder that reads bytes from a peer (S1.2).
/// Each must never crash, must stay within its memory bound and must reject or fail closed.
/// The decoders in TopspotSecurity are fuzzed in `AdversarialTests`.
final class FuzzTests: XCTestCase {
    private let controlSamples: [ControlMessage] = [
        .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi, .usb])),
        .capabilities(CapabilityAdvert(protocolVersion: 7, dataTransports: [])),
        .settings(SessionSettings(mode: .usbOnly, requireCellularEgress: false)),
        .proposeMode(ModeProposal(id: 1, mode: .auto, transport: .peerWiFi)),
        .proposeMode(ModeProposal(id: UInt32.max, mode: .bluetoothOnly, transport: .bluetooth)),
        .modeDecision(ModeDecision(proposalID: 9, accepted: false, reason: "no cable")),
        .modeDecision(ModeDecision(proposalID: 2, accepted: true)),
        .gatewayStatus(GatewayStatus(cellularAvailable: true)),
        .goodbye,
    ]

    // MARK: ControlCodec

    func testControlCodecFailsClosedOnRandomAndMutatedInput() throws {
        let corpus = try controlSamples.map { try ControlCodec.encode($0) }
        var random = FuzzRandom(seed: 0xC0_47_C0_DE)
        var accepted = 0
        for iteration in 0..<5_000 {
            let input: Data
            switch iteration % 4 {
            case 0: input = random.bytes(upTo: 63)
            case 1: input = Data([1]) + random.bytes(upTo: 199)
            default: input = random.mutateAny(corpus)
            }
            do {
                let message = try ControlCodec.decode(input)
                accepted += 1
                XCTAssertLessThanOrEqual(input.count, ControlCodec.maximumEncodedLength, "iteration \(iteration)")
                XCTAssertEqual(input.first, UInt8(ControlCodec.version), "iteration \(iteration)")
                // Whatever is accepted is an ordinary, well-formed message.
                if let again = try? ControlCodec.encode(message) {
                    XCTAssertEqual(try ControlCodec.decode(again), message, "iteration \(iteration)")
                }
            } catch {
                XCTAssertTrue(error is ControlCodecError, "iteration \(iteration): \(error)")
            }
        }
        XCTAssertGreaterThan(accepted, 0, "the corpus itself must still decode, or the fuzzing proves nothing")
    }

    func testControlCodecBoundsSizeAndNestingBeforeParsing() throws {
        let goodbye = try ControlCodec.encode(.goodbye)
        let oversize = Data([1]) + Data(repeating: UInt8(ascii: " "), count: ControlCodec.maximumEncodedLength)
        XCTAssertThrowsError(try ControlCodec.decode(oversize)) {
            XCTAssertEqual($0 as? ControlCodecError, .tooLarge(oversize.count))
        }
        // The deepest nesting the size bound admits must be refused, not recursed into without limit.
        let nested = Data([1]) + Data(repeating: UInt8(ascii: "["), count: ControlCodec.maximumEncodedLength - 1)
        XCTAssertThrowsError(try ControlCodec.decode(nested)) { XCTAssertEqual($0 as? ControlCodecError, .malformed) }
        let objects = Data([1]) + Data(String(repeating: #"{"goodbye":"#, count: 370).utf8)
        XCTAssertLessThanOrEqual(objects.count, ControlCodec.maximumEncodedLength)
        XCTAssertThrowsError(try ControlCodec.decode(objects)) { XCTAssertEqual($0 as? ControlCodecError, .malformed) }
        XCTAssertThrowsError(try ControlCodec.decode(Data([0]) + goodbye.dropFirst())) {
            XCTAssertEqual($0 as? ControlCodecError, .unsupportedVersion(0))
        }
    }

    // MARK: BLEReassembler

    func testReassemblerStaysBoundedAndRecoversAfterGarbage() throws {
        let limit = 512
        var reassembler = BLEReassembler(maximumMessageLength: limit, maximumAge: 5)
        var random = FuzzRandom(seed: 0xB1E_F4A6)
        var corpus: [Data] = []
        for (index, size) in [0, 1, 15, 16, 17, 100, 511, 512, 513].enumerated() {
            let message = random.bytes(size)
            let channel: BLEChannel = index % 2 == 0 ? .control : .data
            let writeLength = 20 + random.below(160)
            if let fragments = try? BLEFragmenter.fragments(of: message, channel: channel, messageID: UInt8(index),
                                                            maximumWriteLength: writeLength) {
                corpus += fragments
            }
        }
        var now: TimeInterval = 0
        var delivered = 0
        for iteration in 0..<20_000 {
            now += random.chance(2) ? 6 : 0.001
            let fragment: Data
            switch random.below(3) {
            case 0: fragment = random.pick(corpus)
            case 1: fragment = random.mutateAny(corpus)
            default: fragment = random.bytes(upTo: 39)
            }
            do {
                if let message = try reassembler.accept(fragment, now: now) {
                    delivered += 1
                    XCTAssertLessThanOrEqual(message.1.count, limit, "iteration \(iteration)")
                }
            } catch {
                XCTAssertTrue(error is BLEFramingError, "iteration \(iteration): \(error)")
            }
            // At most one partial message per channel, each within the limit.
            XCTAssertLessThanOrEqual(reassembler.bufferedBytes, BLEChannel.allCases.count * limit, "iteration \(iteration)")

            if iteration % 1_000 == 999 {
                // Garbage never wedges the reassembler: after a reset an honest message arrives intact.
                reassembler.reset()
                let message = random.bytes(upTo: limit)
                let fragments = try BLEFragmenter.fragments(of: message, channel: .data, messageID: random.byte(),
                                                            maximumWriteLength: 20 + random.below(200))
                var result: Data?
                for piece in fragments {
                    if let complete = try reassembler.accept(piece, now: now) { result = complete.1 }
                }
                XCTAssertEqual(result, message, "iteration \(iteration)")
            }
        }
        XCTAssertGreaterThan(delivered, 0)
    }

    // MARK: BLEFlowEndpoint

    private let flowConfiguration = BLEFlowConfiguration(maximumDataMessageLength: 256, receiveWindow: 1024,
                                                         sendBufferLimit: 4096, maximumControlMessageLength: 128,
                                                         controlQueueLimit: 2048, reassemblyTimeout: 5)

    private func flowCorpus(_ random: inout FuzzRandom) -> [Data] {
        var messages: [(Data, BLEChannel)] = []
        for size in [0, 1, 50, 128, 129] { messages.append((Data([BLEControlKind.application]) + random.bytes(size), .control)) }
        for limit: UInt64 in [0, 100, 1024, 1 << 40, UInt64.max] {
            messages.append((BLECreditGrant(limit: limit).encoded(), .control))
        }
        messages.append((Data([BLEControlKind.credit, 2]) + random.bytes(8), .control))
        messages.append((Data([BLEControlKind.credit, 1]) + random.bytes(7), .control))
        messages.append((Data([BLEControlKind.credit, 1]) + random.bytes(9), .control))
        messages.append((Data([0x55, 1, 2]), .control))
        messages.append((Data(), .control))
        for size in [0, 1, 100, 256, 257] { messages.append((random.bytes(size), .data)) }
        var corpus: [Data] = []
        for (index, entry) in messages.enumerated() {
            let writeLength = [20, 64, 185][index % 3]
            if let fragments = try? BLEFragmenter.fragments(of: entry.0, channel: entry.1, messageID: UInt8(index),
                                                            maximumWriteLength: writeLength) {
                corpus += fragments
            }
        }
        return corpus
    }

    /// Stand-in for the control session's sealing: the right length, no cryptography. The flow
    /// layer never looks inside a sealed grant; the app opens it before `receiveSealedGrant`.
    private func fakeSeal(_ plaintext: Data) -> Data {
        Data([3]) + plaintext + Data(repeating: 0xA5, count: 16)
    }

    /// Queues the sealed grant the endpoint owes, if any, as the adapters do before each offer.
    private func stageSealedGrant(_ endpoint: inout BLEFlowEndpoint) throws {
        guard let grant = endpoint.sealedGrantDue() else { return }
        try endpoint.queueSealedGrant(grant, sealed: fakeSeal(grant.encoded()))
    }

    func testFlowEndpointFailsClosedAndStaysWithinItsWindow() throws {
        let configuration = flowConfiguration
        var random = FuzzRandom(seed: 0xF1_0C_0DE)
        let corpus = flowCorpus(&random)
        let grantCorpus = [UInt64(0), 1, 100, 1024, 1 << 40, UInt64.max].map { BLECreditGrant(limit: $0).encoded() }
        let modes: [BLECreditMode] = [.awaitingAuthentication, .plaintext, .sealed]
        var failures = 0
        for round in 0..<300 {
            let mode = modes[round % modes.count]
            var endpoint = BLEFlowEndpoint(configuration: configuration, maximumWriteLength: 20 + random.below(200),
                                           creditMode: mode == .sealed ? .awaitingAuthentication : mode)
            // Sealed credit is reached the way the apps reach it: by negotiation.
            if mode == .sealed { XCTAssertNil(try endpoint.negotiateCredit(sealed: true)) }
            // Usually, as on a real link, the endpoint has already staged its first grant.
            if random.chance(70) {
                try stageSealedGrant(&endpoint)
                while endpoint.nextFragment() != nil {}
            }
            var now: TimeInterval = 0
            for step in 0..<40 {
                now += random.chance(3) ? 6 : 0.01
                let failedBefore = endpoint.failure
                let creditBefore = endpoint.metrics(now: now).availableCredit
                // Sometimes an opened sealed grant, well formed or not, instead of a fragment.
                if random.chance(15) {
                    let plaintext = random.chance(50) ? random.pick(grantCorpus) : random.mutateAny(grantCorpus)
                    do {
                        _ = try endpoint.receiveSealedGrant(plaintext)
                        XCTAssertNil(failedBefore, "round \(round) step \(step): a failed endpoint accepted a grant")
                        XCTAssertNotEqual(mode, .plaintext, "plaintext credit refuses sealed grants")
                    } catch {
                        XCTAssertNotNil(error as? BLEFlowError, "round \(round) step \(step): \(error)")
                        XCTAssertNotNil(endpoint.failure)
                        if failedBefore == nil { failures += 1 }
                    }
                    if mode == .awaitingAuthentication {
                        XCTAssertEqual(endpoint.metrics(now: now).availableCredit, 0, "no credit before negotiation")
                    }
                    continue
                }
                let fragment: Data
                switch random.below(3) {
                case 0: fragment = random.pick(corpus)
                case 1: fragment = random.mutateAny(corpus)
                default: fragment = random.bytes(upTo: 47)
                }
                do {
                    let inbound = try endpoint.receive(fragment, now: now)
                    XCTAssertNil(failedBefore, "round \(round) step \(step): a failed endpoint accepted input")
                    if case .control(let body)? = inbound {
                        XCTAssertLessThanOrEqual(body.count, configuration.maximumControlMessageLength)
                    }
                    // Only plaintext credit lets a fragment from the radio raise credit.
                    if mode != .plaintext {
                        XCTAssertNotEqual(inbound, .creditGranted, "round \(round) step \(step)")
                        XCTAssertEqual(endpoint.metrics(now: now).availableCredit, creditBefore,
                                       "round \(round) step \(step): radio input raised credit")
                    }
                } catch {
                    guard let flowError = error as? BLEFlowError else {
                        XCTFail("round \(round) step \(step): unexpected error \(error)")
                        break
                    }
                    if failedBefore == nil { failures += 1 }
                    // Fail closed: the first error sticks and data stops.
                    XCTAssertEqual(endpoint.failure, failedBefore ?? flowError, "round \(round) step \(step)")
                    XCTAssertEqual(endpoint.freeSendBufferBytes, 0)
                    XCTAssertThrowsError(try endpoint.enqueueData(Data([1]), now: now))
                }
                if random.chance(30) { _ = endpoint.readData() }
                if random.chance(30) {
                    if endpoint.failure == nil { try stageSealedGrant(&endpoint) }
                    _ = endpoint.nextFragment()
                }
                let metrics = endpoint.metrics(now: now)
                XCTAssertLessThanOrEqual(metrics.unreadDataBytes, configuration.receiveWindow, "round \(round) step \(step)")
                if mode == .awaitingAuthentication {
                    XCTAssertEqual(metrics.unreadDataBytes, 0, "no data is accepted before negotiation")
                    XCTAssertEqual(metrics.grantsSent, 0, "no grant is sent before negotiation")
                }
            }
        }
        XCTAssertGreaterThan(failures, 0)
    }

    func testDataBeyondTheGrantFailsTheEndpoint() throws {
        var receiver = BLEFlowEndpoint(configuration: flowConfiguration, maximumWriteLength: 185, creditMode: .plaintext)
        XCTAssertNotNil(receiver.nextFragment(), "initial grant of one window")
        var fragmentID: UInt8 = 0
        func data(_ size: Int) throws -> [Data] {
            defer { fragmentID &+= 1 }
            return try BLEFragmenter.fragments(of: Data(repeating: 0xEE, count: size), channel: .data,
                                               messageID: fragmentID, maximumWriteLength: 185)
        }
        for _ in 0..<4 {
            for fragment in try data(256) { _ = try receiver.receive(fragment, now: 0) }
        }
        let overrun = try data(256)
        var thrown: Error?
        for fragment in overrun {
            do { _ = try receiver.receive(fragment, now: 0) } catch { thrown = error; break }
        }
        XCTAssertEqual(thrown as? BLEFlowError, .creditExceeded(received: 1280, limit: 1024))
        XCTAssertEqual(receiver.metrics(now: 0).unreadDataBytes, 1024)
        XCTAssertThrowsError(try receiver.receive(try data(1)[0], now: 0)) {
            XCTAssertEqual($0 as? BLEFlowError, .creditExceeded(received: 1280, limit: 1024))
        }
    }

    /// docs/SECURITY.md gap 2, still open with an older peer: under plaintext credit a radio
    /// attacker can forge a grant. The forged grant makes the sender overrun, and the receiver
    /// detects the overrun instead of buffering past its window. Under sealed credit the same
    /// grant is refused (`BLEFlowAuthTests`).
    func testForgedCreditGrantOnlyCausesADetectedOverrun() throws {
        var sender = BLEFlowEndpoint(configuration: flowConfiguration, maximumWriteLength: 185, creditMode: .plaintext)
        var receiver = BLEFlowEndpoint(configuration: flowConfiguration, maximumWriteLength: 185, creditMode: .plaintext)
        while let fragment = receiver.nextFragment() { _ = try sender.receive(fragment, now: 0) }
        let forged = try BLEFragmenter.fragments(of: BLECreditGrant(limit: UInt64.max).encoded(), channel: .control,
                                                 messageID: 200, maximumWriteLength: 185)
        for fragment in forged { XCTAssertEqual(try sender.receive(fragment, now: 0), .creditGranted) }
        XCTAssertTrue(try sender.enqueueDataStream(Data(repeating: 7, count: 2048), now: 0))
        var steps = 0
        while let fragment = sender.nextFragment() {
            steps += 1
            XCTAssertLessThan(steps, 1_000)
            do { _ = try receiver.receive(fragment, now: 0) } catch { break }
        }
        XCTAssertEqual(receiver.failure, .creditExceeded(received: 1280, limit: 1024))
        XCTAssertEqual(receiver.metrics(now: 0).unreadDataBytes, 1024)
    }

    // MARK: ResumeRecord

    func testResumeRecordDecoderFailsClosedOnRandomAndMutatedInput() throws {
        let corpus = [
            try ResumeRecord.encode([]),
            try ResumeRecord.encode([StreamPosition(i: 1, r: 0, f: false)]),
            try ResumeRecord.encode((0..<UInt32(50)).map { StreamPosition(i: $0 * 3, r: UInt64($0) << 33, f: $0 % 2 == 0) }),
        ]
        var random = FuzzRandom(seed: 0x75_52_31)
        var accepted = 0
        for iteration in 0..<4_000 {
            let input: Data
            switch iteration % 4 {
            case 0: input = random.bytes(upTo: 63)
            case 1: input = ResumeRecord.marker + random.bytes(upTo: 127)
            default: input = random.mutateAny(corpus)
            }
            do {
                let positions = try ResumeRecord.decode(input)
                accepted += 1
                XCTAssertTrue(ResumeRecord.isResumeRecord(input), "iteration \(iteration)")
                XCTAssertLessThanOrEqual(positions.count, ResumeRecord.maximumStreams, "iteration \(iteration)")
                XCTAssertEqual(Set(positions.map(\.i)).count, positions.count, "iteration \(iteration): duplicate stream")
            } catch {
                XCTAssertTrue(error is ResumeRecordError, "iteration \(iteration): \(error)")
            }
        }
        XCTAssertGreaterThan(accepted, 0)
    }

    func testResumeRecordRefusesDeepNestingAtTheLargestRecord() {
        // 65 519 bytes is the largest sealed-record plaintext (`SealedRecordCodec.maximumPlaintext`).
        let nested = ResumeRecord.marker + Data(repeating: UInt8(ascii: "["), count: 65_519 - ResumeRecord.marker.count)
        XCTAssertThrowsError(try ResumeRecord.decode(nested)) { XCTAssertEqual($0 as? ResumeRecordError, .malformed) }
        let wrongTypes = ResumeRecord.marker + Data(#"[{"f":1,"i":-1,"r":"x"}]"#.utf8)
        XCTAssertThrowsError(try ResumeRecord.decode(wrongTypes)) { XCTAssertEqual($0 as? ResumeRecordError, .malformed) }
    }
}
