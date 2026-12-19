import Foundation
import XCTest
import TopspotCore

// S1 decoder fuzzing, second pass: the gaps `FuzzTests` left in TopspotCore's decoders. Inputs
// handed over as slices that do not start at index 0, every truncation and boundary length,
// wrong versions and kinds, hostile JSON within the size bounds, determinism (the same bytes,
// whole or sliced, give the same result) and round trips. Every helper here is file-private
// and prefixed `DF`/`df`, so no other test file's helper is shadowed. Fixed seeds only.

/// Fixed-seed draws on `SplitMix64` (Support.swift).
private struct DFSource {
    var random: SplitMix64

    init(seed: UInt64) { random = SplitMix64(seed: seed) }

    mutating func below(_ bound: Int) -> Int { random.below(bound) }

    mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: random.next()) }

    mutating func bytes(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(max(0, count))
        for _ in 0..<max(0, count) { out.append(byte()) }
        return out
    }

    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }

    /// Between zero and `maximum` random bytes.
    mutating func bytes(upTo maximum: Int) -> [UInt8] {
        let count = below(maximum + 1)
        return bytes(count)
    }

    /// A mutation of a corpus entry picked at random.
    mutating func mutateAny(_ corpus: [[UInt8]]) -> [UInt8] {
        let input = pick(corpus)
        return mutate(input, corpus: corpus)
    }

    /// One to four structural mutations: bit flip, boundary byte, random byte, insertion,
    /// deletion, truncation, duplication of a run, splice with another corpus entry.
    mutating func mutate(_ input: [UInt8], corpus: [[UInt8]]) -> [UInt8] {
        var bytes = input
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
                    let value = boundary[below(boundary.count)]
                    bytes[at] = value
                }
            case 2:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let value = byte()
                    bytes[at] = value
                }
            case 3:
                let at = below(bytes.count + 1)
                let length = 1 + below(16)
                let extra = self.bytes(length)
                bytes.insert(contentsOf: extra, at: at)
            case 4:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(16))
                    bytes.removeSubrange(at..<(at + count))
                }
            case 5:
                let keep = below(bytes.count + 1)
                bytes = Array(bytes.prefix(keep))
            case 6:
                if !bytes.isEmpty {
                    let at = below(bytes.count)
                    let count = min(bytes.count - at, 1 + below(32))
                    let run = Array(bytes[at..<(at + count)])
                    let target = below(bytes.count + 1)
                    bytes.insert(contentsOf: run, at: target)
                }
            default:
                if !corpus.isEmpty {
                    let other = pick(corpus)
                    let cut = below(bytes.count + 1)
                    let from = below(other.count + 1)
                    bytes = Array(bytes[..<cut]) + Array(other[from...])
                }
            }
        }
        return bytes
    }
}

/// `bytes` as a `Data` slice starting at index 3, with other bytes on both sides of it in the
/// same storage, as an adapter may hand over part of a larger read.
private func dfSlice(_ bytes: [UInt8]) -> Data {
    let padded = Data([0xEE, 0xEE, 0xEE]) + Data(bytes) + Data([0xDD])
    return padded[3..<(3 + bytes.count)]
}

/// A decoder's result in comparable form: the value, or the error's description.
private enum DFOutcome<Value: Equatable>: Equatable {
    case value(Value)
    case failure(String)
}

private func dfOutcome<Value: Equatable>(_ body: () throws -> Value) -> DFOutcome<Value> {
    do { return .value(try body()) } catch { return .failure(String(describing: error)) }
}

private func dfFailure<Value: Equatable>(_ error: Error) -> DFOutcome<Value> { .failure(String(describing: error)) }

private func dfText(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

/// One message the reassembler delivered.
private struct DFDelivered: Equatable {
    let channel: UInt8
    let bytes: [UInt8]
}

private func dfAccept(_ reassembler: inout BLEReassembler, _ fragment: Data, now: TimeInterval) -> DFOutcome<DFDelivered?> {
    dfOutcome { try reassembler.accept(fragment, now: now).map { DFDelivered(channel: $0.0.rawValue, bytes: [UInt8]($0.1)) } }
}

/// Every control message case, including the feature-gated additions to version 1.
private let dfControlSamples: [ControlMessage] = [
    .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi, .usb])),
    .capabilities(CapabilityAdvert(protocolVersion: 1, dataTransports: [.bluetooth], features: [])),
    .settings(SessionSettings(mode: .peerWiFiOnly, requireCellularEgress: true)),
    .proposeMode(ModeProposal(id: UInt32.max, mode: .usbOnly, transport: .usb)),
    .modeDecision(ModeDecision(proposalID: 0, accepted: false, reason: "busy")),
    .gatewayStatus(GatewayStatus(cellularAvailable: false)),
    .goodbye,
    .gatewayDemand(GatewayDemandReport(queuedBytes: 4096, oldestQueuedAgeMilliseconds: 250,
                                       bytesFromInternet: 7, spanMilliseconds: 1000)),
    .gatewayDemand(GatewayDemandReport(queuedBytes: 0, oldestQueuedAgeMilliseconds: 0, bytesFromInternet: 0,
                                       spanMilliseconds: 0)),
    .ping(ControlPing(id: 7)),
    .pong(ControlPing(id: UInt32.max)),
]

/// Route journal targets and values, documentation addresses only (RFC 5737, RFC 3849).
private enum DFJournal {
    static let v4Low = JournalTarget.route(family: .ipv4, destination: "0.0.0.0/1")
    static let v6Low = JournalTarget.route(family: .ipv6, destination: "::/1")
    static let dns = JournalTarget.dnsResolvers(service: "com.example.topspot.tunnel")
    static let proxy = JournalTarget.proxy(service: "com.example.topspot.tunnel", kind: .socks)
    static let utun = JournalValue.route(JournalRoute(interface: "utun7"))
    static let resolvers = JournalValue.resolvers(["192.0.2.53", "2001:db8::53"])
    static let routerDNS = JournalValue.resolvers(["192.0.2.1"])
    static let socks = JournalValue.proxy(JournalProxy(enabled: true, host: "127.0.0.1", port: 17890))

    static func sample() throws -> RouteJournal {
        var journal = RouteJournal(policy: .failClosed)
        try journal.record(v4Low, prior: nil, applied: utun)
        try journal.record(v6Low, prior: nil, applied: utun)
        try journal.record(dns, prior: routerDNS, applied: resolvers)
        try journal.record(proxy, prior: nil, applied: socks)
        try journal.record(v4Low, prior: utun, applied: nil)
        return journal
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// A persisted journal built from entry texts, in the layout `RouteJournal.encode` writes.
    static func wire(_ entries: [String], format: String = #""topspot.route-journal""#,
                     policy: String = #""failClosed""#, version: String = "1") -> Data {
        Data("{\"entries\":[\(entries.joined(separator: ","))],\"format\":\(format),\"policy\":\(policy),\"version\":\(version)}".utf8)
    }
}

/// Trace lines as the recorder writes them, plus lines that look sensitive.
private let dfTraceCorpus: [String] = [
    traceLine(0, "status", "connectingControl"),
    traceLine(0.5, "dataLinkReady", "peerWiFi"),
    traceLine(1, "status", "online(peerWiFi)"),
    traceLine(10, "status", "offline(dataPathFailed(peerWiFi))"),
    traceLine(14.5, "status", "online(peerWiFi)"),
    traceLine(15, "resume", "2"),
    traceLine(30, "status", "controlRecovering(none, attempt 1)"),
    traceLine(40, "status", "offline(noCellular)"),
    traceLine(41, "bleFlow", "tx 100, rx 200, queue 0, age 0.0 s, stalls 0"),
    traceLine(41, "bleGrants", "grants tx/rx 1/2, control bytes tx/rx 30/40"),
    traceLine(42, "bleFlow", "tx 18446744073709551615, rx 18446744073709551615, queue 18446744073709551615, age 99999 s, stalls 18446744073709551615, stalled"),
    traceLine(42, "bleGrants", "grants tx/rx 0/18446744073709551615, control bytes tx/rx 0/0"),
    traceLine(43, "creditMode", "sealed"),
    traceLine(44, "pathAccepted", "peerWiFi"),
    traceLine(50, "queue", "0 bytes, oldest 0.0 s"),
    traceLine(1e300, "status", "online(peerWiFi)"),
    traceLine(0, "lifecycle", "locked"),
    traceLine(5, "cellular", "unavailable"),
    traceLine(6, "dataLinkFailed", "peerWiFi"),
    traceLine(7, "status", "192.0.2.1"),
    traceLine(8, "status", "gateway.example.org"),
    traceLine(9, "status", "00:00:5e:00:53:01"),
    #"{"kind":"status","t":11,"value":"192\u002e0\u002e2\u002e1"}"#,
    #"{"kind":"st\u0061tus","t":12,"value":"online(peerWiFi)"}"#,
]

final class DecoderFuzzTests: XCTestCase {
    // MARK: ControlCodec

    func testControlCodecTruncatedAndSlicedEncodingsAgree() throws {
        for message in dfControlSamples {
            let encoded = [UInt8](try ControlCodec.encode(message))
            XCTAssertEqual(try ControlCodec.decode(dfSlice(encoded)), message)
            for length in 0...encoded.count {
                let prefix = Array(encoded.prefix(length))
                let whole = dfOutcome { try ControlCodec.decode(Data(prefix)) }
                XCTAssertEqual(whole, dfOutcome { try ControlCodec.decode(dfSlice(prefix)) }, "\(message) cut at \(length)")
                XCTAssertEqual(whole, dfOutcome { try ControlCodec.decode(Data(prefix)) }, "deterministic")
                let expected: DFOutcome<ControlMessage>
                if length == 0 {
                    expected = dfFailure(ControlCodecError.empty)
                } else if length == encoded.count {
                    expected = .value(message)
                } else {
                    // Every message is a JSON object, so no proper prefix is a document.
                    expected = dfFailure(ControlCodecError.malformed)
                }
                XCTAssertEqual(whole, expected, "\(message) cut at \(length)")
            }
        }
    }

    func testControlCodecSizeBoundIsExactAndCheckedBeforeTheVersion() throws {
        let json = [UInt8](try ControlCodec.encode(.goodbye).dropFirst())
        let room = ControlCodec.maximumEncodedLength - 1 - json.count
        let atBound = [UInt8(ControlCodec.version)] + json + [UInt8](repeating: UInt8(ascii: " "), count: room)
        XCTAssertEqual(atBound.count, ControlCodec.maximumEncodedLength)
        XCTAssertEqual(try ControlCodec.decode(dfSlice(atBound)), .goodbye, "white space up to the bound is still JSON")
        let over = atBound + [UInt8(ascii: " ")]
        XCTAssertThrowsError(try ControlCodec.decode(dfSlice(over))) {
            XCTAssertEqual($0 as? ControlCodecError, .tooLarge(over.count))
        }
        for version in 0...255 where version != ControlCodec.version {
            XCTAssertThrowsError(try ControlCodec.decode(dfSlice([UInt8(version)] + json))) {
                XCTAssertEqual($0 as? ControlCodecError, .unsupportedVersion(UInt8(version)))
            }
            XCTAssertThrowsError(try ControlCodec.decode(dfSlice([UInt8(version)] + over.dropFirst()))) {
                XCTAssertEqual($0 as? ControlCodecError, .tooLarge(over.count), "size before version")
            }
        }
    }

    /// Values outside each field's documented range, wrong JSON types and hostile JSON
    /// constructs, all within the size bound: each is refused as `malformed` or, where JSON
    /// allows it, decoded to an ordinary message that round-trips.
    func testControlCodecRefusesOutOfRangeAndHostileJSON() throws {
        func text(_ message: ControlMessage) throws -> String { dfText([UInt8](try ControlCodec.encode(message).dropFirst())) }
        let demand = try text(.gatewayDemand(GatewayDemandReport(queuedBytes: 4096, oldestQueuedAgeMilliseconds: 250,
                                                                 bytesFromInternet: 7, spanMilliseconds: 1000)))
        let ping = try text(.ping(ControlPing(id: 7)))
        let proposal = try text(.proposeMode(ModeProposal(id: 9, mode: .auto, transport: .peerWiFi)))
        let advert = try text(.capabilities(CapabilityAdvert(protocolVersion: 1, dataTransports: [.usb], features: [])))
        // Each pair: the text to replace in a valid encoding, and what replaces it.
        let outOfRange: [(String, String, String)] = [
            (demand, #""v":1"#, #""v":2"#),
            (demand, #""q":4096"#, #""q":1073741825"#),
            (demand, #""q":4096"#, #""q":4294967296"#),
            (demand, #""q":4096"#, #""q":-1"#),
            (demand, #""age":250"#, #""age":3600001"#),
            (demand, #""down":7"#, #""down":9007199254740992"#),
            (demand, #""down":7"#, #""down":18446744073709551616"#),
            (demand, #""span":1000"#, #""span":60001"#),
            (demand, #""q":4096"#, #""q":0"#),  // queue empty but an age: refused
            (ping, #""id":7"#, #""id":-1"#),
            (ping, #""id":7"#, #""id":4294967296"#),
            (ping, #""id":7"#, #""id":1.5"#),
            (ping, #""id":7"#, #""id":1e309"#),
            (ping, #""id":7"#, #""id":"7""#),
            (ping, #""id":7"#, #""id":null"#),
            (ping, #""id":7"#, #""id":123456789012345678901234567890"#),
            (proposal, #""mode":"auto""#, #""mode":"hotspot""#),
            (proposal, #""transport":"peerWiFi""#, #""transport":"personalHotspot""#),
            (advert, #""protocolVersion":1"#, #""protocolVersion":9223372036854775808"#),
            (advert, #"["usb"]"#, #"["usb","laser"]"#),
            (advert, #"["usb"]"#, #""usb""#),
        ]
        for (valid, from, to) in outOfRange {
            let hostile = valid.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(hostile, valid, "the template holds \(from)")
            let input = [UInt8(ControlCodec.version)] + Array(hostile.utf8)
            XCTAssertEqual(dfOutcome { try ControlCodec.decode(dfSlice(input)) }, dfFailure(ControlCodecError.malformed), hostile)
        }

        let nested = String(repeating: "[", count: 600) + String(repeating: "]", count: 600)
        let manyTransports = Array(repeating: #""usb""#, count: 500).joined(separator: ",")
        var hostile: [[UInt8]] = [
            #"{}"#, #"[]"#, #"null"#, #"1"#, #""goodbye""#, #"true"#, #"NaN"#, #"Infinity"#,
            #"{"goodbye":{},"goodbye":{}}"#,
            #"{"goodbye":{},"ping":{"_0":{"id":1}}}"#,
            #"{"good\u0062ye":{}}"#,
            #"{"goodbye":{"unknown":[1,2,3]}}"#,
            #"{"goodbye":{"x":\#(nested)}}"#,
            #"{"modeDecision":{"_0":{"accepted":true,"proposalID":1,"reason":"\ud800"}}}"#,
            #"{"modeDecision":{"_0":{"accepted":true,"proposalID":1,"reason":"\u0000"}}}"#,
            #"{"modeDecision":{"_0":{"accepted":true,"proposalID":1,"reason":\#(nested)}}}"#,
            #"{"capabilities":{"_0":{"dataTransports":[\#(manyTransports)],"protocolVersion":1}}}"#,
            #"{"capabilities":{"_0":{"dataTransports":[],"features":4294967295,"protocolVersion":-9}}}"#,
            #"{"capabilities":{"_0":{"dataTransports":[],"features":-1,"protocolVersion":1}}}"#,
            "\u{FEFF}{\"goodbye\":{}}",
        ].map { Array($0.utf8) }
        hostile.append(Array(#"{"modeDecision":{"_0":{"accepted":true,"proposalID":1,"reason":""#.utf8) + [0xFF, 0xC0, 0x80]
                       + Array(#""}}}"#.utf8))
        for body in hostile {
            let input = [UInt8(ControlCodec.version)] + body
            XCTAssertLessThanOrEqual(input.count, ControlCodec.maximumEncodedLength)
            let outcome = dfOutcome { try ControlCodec.decode(dfSlice(input)) }
            XCTAssertEqual(outcome, dfOutcome { try ControlCodec.decode(Data(input)) }, dfText(body))
            switch outcome {
            case .value(let message):
                // Accepted only as an ordinary message: it encodes and decodes to itself.
                if let again = try? ControlCodec.encode(message) {
                    XCTAssertEqual(try ControlCodec.decode(again), message, dfText(body))
                }
            case .failure(let reason):
                XCTAssertEqual(reason, String(describing: ControlCodecError.malformed), dfText(body))
            }
        }
    }

    func testControlCodecMutationsAreDeterministicAsSlices() throws {
        let corpus = try dfControlSamples.map { [UInt8](try ControlCodec.encode($0)) }
        var source = DFSource(seed: 0xDF_C0_47)
        var accepted = 0
        for iteration in 0..<3_000 {
            let input = iteration % 5 == 0 ? [1] + source.bytes(upTo: 79) : source.mutateAny(corpus)
            let whole = dfOutcome { try ControlCodec.decode(Data(input)) }
            XCTAssertEqual(whole, dfOutcome { try ControlCodec.decode(dfSlice(input)) }, "iteration \(iteration)")
            if case .value(let message) = whole {
                accepted += 1
                if let again = try? ControlCodec.encode(message) {
                    XCTAssertEqual(try ControlCodec.decode(again), message, "iteration \(iteration)")
                }
            } else if case .failure(let reason) = whole {
                XCTAssertTrue(reason == "empty" || reason == "malformed" || reason.hasPrefix("unsupportedVersion(")
                              || reason.hasPrefix("tooLarge("), "iteration \(iteration): \(reason)")
            }
        }
        XCTAssertGreaterThan(accepted, 0)
    }

    // MARK: BLEReassembler

    func testReassemblerHeaderBoundariesAsSlices() {
        let limit = 512
        func first(_ channel: UInt8, last: Bool, declared: Int, payload: Int) -> [UInt8] {
            let lastBit: UInt8 = last ? 0x40 : 0
            var bytes: [UInt8] = [channel | 0x80 | lastBit, 9, UInt8(truncatingIfNeeded: declared >> 8),
                                  UInt8(truncatingIfNeeded: declared)]
            bytes += [UInt8](repeating: 0x5A, count: payload)
            return bytes
        }
        let control = BLEChannel.control.rawValue, data = BLEChannel.data.rawValue
        // Fragment, then the outcome of a fresh reassembler accepting it.
        var cases: [([UInt8], DFOutcome<DFDelivered?>)] = [
            ([], dfFailure(BLEFramingError.emptyFragment)),
            ([0xC0], dfFailure(BLEFramingError.emptyFragment)),
            ([0xC0, 1], dfFailure(BLEFramingError.emptyFragment)),
            ([0xC0, 1, 0], dfFailure(BLEFramingError.emptyFragment)),
            (first(control, last: true, declared: 0, payload: 0), .value(DFDelivered(channel: control, bytes: []))),
            (first(data, last: true, declared: 1, payload: 1), .value(DFDelivered(channel: data, bytes: [0x5A]))),
            (first(data, last: true, declared: 1, payload: 0), dfFailure(BLEFramingError.lengthMismatch(.data))),
            (first(data, last: false, declared: 0, payload: 1), dfFailure(BLEFramingError.lengthMismatch(.data))),
            (first(data, last: true, declared: limit, payload: limit),
             .value(DFDelivered(channel: data, bytes: [UInt8](repeating: 0x5A, count: limit)))),
            (first(data, last: false, declared: limit, payload: 0), .value(nil)),
            (first(data, last: false, declared: limit + 1, payload: 0), dfFailure(BLEFramingError.messageTooLarge(limit + 1))),
            (first(control, last: true, declared: 65_535, payload: 16), dfFailure(BLEFramingError.messageTooLarge(65_535))),
            ([0x40 | data, 9, 1, 2, 3], dfFailure(BLEFramingError.continuationWithoutStart(.data))),
            ([control, 9], dfFailure(BLEFramingError.continuationWithoutStart(.control))),
        ]
        for channel in UInt8(2)...UInt8(63) {
            cases.append((first(channel, last: true, declared: 0, payload: 0), dfFailure(BLEFramingError.unknownChannel(channel))))
        }
        for (fragment, expected) in cases {
            var whole = BLEReassembler(maximumMessageLength: limit, maximumAge: 5)
            var sliced = BLEReassembler(maximumMessageLength: limit, maximumAge: 5)
            let wholeOutcome = dfAccept(&whole, Data(fragment), now: 0)
            let slicedOutcome = dfAccept(&sliced, dfSlice(fragment), now: 0)
            XCTAssertEqual(wholeOutcome, expected, "\(fragment.prefix(6))")
            XCTAssertEqual(slicedOutcome, expected, "\(fragment.prefix(6)) as a slice")
            XCTAssertLessThanOrEqual(sliced.bufferedBytes, limit)
        }
    }

    /// A message cut, or grown by a byte, at any fragment is never delivered, whole or sliced,
    /// whatever the clock reads; the honest fragments are delivered.
    func testReassemblerNeverDeliversATruncatedOrExtendedMessage() throws {
        var source = DFSource(seed: 0xDF_B1E)
        let message = source.bytes(300)
        let fragments = try BLEFragmenter.fragments(of: Data(message), channel: .data, messageID: 3, maximumWriteLength: 23)
            .map { [UInt8]($0) }
        XCTAssertGreaterThan(fragments.count, 10)
        let clocks: [TimeInterval] = [0, 1, .nan, -.infinity, 1e308]
        var honest = BLEReassembler(maximumMessageLength: 512, maximumAge: 5)
        var delivered: [DFOutcome<DFDelivered?>] = []
        for fragment in fragments { delivered.append(dfAccept(&honest, dfSlice(fragment), now: 0)) }
        XCTAssertEqual(delivered.last, DFOutcome<DFDelivered?>.value(DFDelivered(channel: BLEChannel.data.rawValue, bytes: message)))

        for index in fragments.indices {
            var variants: [[UInt8]] = (0..<fragments[index].count).map { Array(fragments[index].prefix($0)) }
            variants.append(fragments[index] + [0xA5])
            for (variantIndex, variant) in variants.enumerated() {
                let now = clocks[variantIndex % clocks.count]
                var whole = BLEReassembler(maximumMessageLength: 512, maximumAge: 5)
                var sliced = BLEReassembler(maximumMessageLength: 512, maximumAge: 5)
                var failures = 0
                for (position, fragment) in fragments.enumerated() {
                    let input = position == index ? variant : fragment
                    let outcome = dfAccept(&whole, Data(input), now: now)
                    let slicedOutcome = dfAccept(&sliced, dfSlice(input), now: now)
                    XCTAssertEqual(outcome, slicedOutcome, "fragment \(index) variant \(variantIndex)")
                    switch outcome {
                    case .value(let result): XCTAssertNil(result, "fragment \(index) variant \(variantIndex): delivered")
                    case .failure: failures += 1
                    }
                    XCTAssertLessThanOrEqual(whole.bufferedBytes, 512)
                }
                XCTAssertGreaterThan(failures, 0, "fragment \(index) variant \(variantIndex): no error")
            }
        }
    }

    // MARK: BLECreditGrant

    func testCreditGrantDecoderAtEveryLengthVersionAndKind() {
        let length = BLECreditGrant.encodedLength
        for limit: UInt64 in [0, 1, 0xFF, 1 << 32, UInt64.max - 1, UInt64.max] {
            let encoded = [UInt8](BLECreditGrant(limit: limit).encoded())
            XCTAssertEqual(encoded.count, length)
            for count in 0...(length + 3) {
                let input = Array((encoded + [0xC7, 0x01, 0xFF]).prefix(count))
                let expected: DFOutcome<BLECreditGrant>
                if count > length {
                    expected = dfFailure(BLEFlowError.creditMessageTooLarge(count))
                } else if count < length {
                    expected = dfFailure(BLEFlowError.malformedCreditMessage)
                } else {
                    expected = .value(BLECreditGrant(limit: limit))
                }
                XCTAssertEqual(dfOutcome { try BLECreditGrant.decode(Data(input)) }, expected, "limit \(limit) count \(count)")
                XCTAssertEqual(dfOutcome { try BLECreditGrant.decode(dfSlice(input)) }, expected, "limit \(limit) count \(count)")
            }
        }
        let valid = [UInt8](BLECreditGrant(limit: 99).encoded())
        for value in 0...255 {
            var kind = valid
            kind[0] = UInt8(value)
            var version = valid
            version[1] = UInt8(value)
            let expectedKind: DFOutcome<BLECreditGrant> = UInt8(value) == BLEControlKind.credit
                ? .value(BLECreditGrant(limit: 99)) : dfFailure(BLEFlowError.malformedCreditMessage)
            let expectedVersion: DFOutcome<BLECreditGrant> = UInt8(value) == BLECreditGrant.version
                ? .value(BLECreditGrant(limit: 99)) : dfFailure(BLEFlowError.unsupportedCreditVersion(UInt8(value)))
            XCTAssertEqual(dfOutcome { try BLECreditGrant.decode(dfSlice(kind)) }, expectedKind, "kind \(value)")
            XCTAssertEqual(dfOutcome { try BLECreditGrant.decode(dfSlice(version)) }, expectedVersion, "version \(value)")
        }
    }

    // MARK: ResumeRecord

    func testResumeRecordBoundariesTruncationsAndSlices() throws {
        let positions = [StreamPosition(i: 0, r: 0, f: false), StreamPosition(i: UInt32.max, r: UInt64(1) << 53, f: true)]
        let encoded = [UInt8](try ResumeRecord.encode(positions))
        XCTAssertEqual(try ResumeRecord.decode(dfSlice(encoded)), positions)
        let marker = ResumeRecord.marker.count
        for count in 0...encoded.count {
            let prefix = Array(encoded.prefix(count))
            let expected: DFOutcome<[StreamPosition]>
            if count < marker {
                expected = dfFailure(ResumeRecordError.notAResumeRecord)
            } else if count < encoded.count {
                expected = dfFailure(ResumeRecordError.malformed)
            } else {
                expected = .value(positions)
            }
            XCTAssertEqual(dfOutcome { try ResumeRecord.decode(dfSlice(prefix)) }, expected, "cut at \(count)")
            XCTAssertEqual(dfOutcome { try ResumeRecord.decode(Data(prefix)) }, expected, "cut at \(count)")
        }
        func record(_ json: String) -> [UInt8] { [UInt8](ResumeRecord.marker) + Array(json.utf8) }
        func entry(_ i: String, _ r: String = "0", _ f: String = "false") -> String { #"{"f":\#(f),"i":\#(i),"r":\#(r)}"# }
        let cases: [([UInt8], DFOutcome<[StreamPosition]>)] = [
            (Array("TSR0[]".utf8), dfFailure(ResumeRecordError.notAResumeRecord)),
            (Array("tsr1[]".utf8), dfFailure(ResumeRecordError.notAResumeRecord)),
            (record(""), dfFailure(ResumeRecordError.malformed)),
            (record("null"), dfFailure(ResumeRecordError.malformed)),
            (record("{}"), dfFailure(ResumeRecordError.malformed)),
            (record("[]"), .value([])),
            (record("[" + entry("5") + "," + entry("5", "1") + "]"), dfFailure(ResumeRecordError.duplicateStream(5))),
            (record("[" + entry("4294967296") + "]"), dfFailure(ResumeRecordError.malformed)),
            (record("[" + entry("-1") + "]"), dfFailure(ResumeRecordError.malformed)),
            (record("[" + entry("1", "18446744073709551616") + "]"), dfFailure(ResumeRecordError.malformed)),
            (record("[" + entry("1", "1.5") + "]"), dfFailure(ResumeRecordError.malformed)),
            (record("[" + entry("1", "0", "1") + "]"), dfFailure(ResumeRecordError.malformed)),
            (record("[" + entry("1", "0", "\"true\"") + "]"), dfFailure(ResumeRecordError.malformed)),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(dfOutcome { try ResumeRecord.decode(dfSlice(input)) }, expected, dfText(input))
        }
        // The decoder's own stream bound, exactly and one over it. (Records this large exceed
        // one sealed record, which caps a real resume record well below the bound.)
        let atBound = record("[" + (0..<ResumeRecord.maximumStreams).map { entry(String($0)) }.joined(separator: ",") + "]")
        XCTAssertEqual(try ResumeRecord.decode(dfSlice(atBound)).count, ResumeRecord.maximumStreams)
        let overBound = record("[" + (0...ResumeRecord.maximumStreams).map { entry(String($0)) }.joined(separator: ",") + "]")
        XCTAssertThrowsError(try ResumeRecord.decode(dfSlice(overBound))) {
            XCTAssertEqual($0 as? ResumeRecordError, .tooManyStreams(ResumeRecord.maximumStreams + 1))
        }
    }

    func testResumeRecordMutationsAreDeterministicAsSlices() throws {
        let empty = [UInt8](try ResumeRecord.encode([]))
        let twelve = [UInt8](try ResumeRecord.encode((0..<UInt32(12)).map { StreamPosition(i: $0 * 7, r: UInt64($0) << 40, f: $0 % 3 == 0) }))
        let corpus = [empty, twelve]
        var source = DFSource(seed: 0xDF_75_52)
        for iteration in 0..<2_000 {
            let input = source.mutateAny(corpus)
            let whole = dfOutcome { try ResumeRecord.decode(Data(input)) }
            XCTAssertEqual(whole, dfOutcome { try ResumeRecord.decode(dfSlice(input)) }, "iteration \(iteration)")
            if case .value(let positions) = whole {
                XCTAssertEqual(try ResumeRecord.decode(try ResumeRecord.encode(positions)), positions.sorted { $0.i < $1.i },
                               "iteration \(iteration)")
            }
        }
    }

    // MARK: RouteJournal

    /// Found by this pass: `decode` accepts any increasing sequences, so a stored journal could
    /// end at `UInt64.max`, and the next `record` trapped on `+ 1`. It now refuses.
    func testRouteJournalAtTheLastSequenceRefusesAnotherRecord() throws {
        var journal = RouteJournal()
        try journal.record(DFJournal.v4Low, prior: nil, applied: DFJournal.utun)
        let text = String(decoding: try journal.encode(), as: UTF8.self)
        let last = text.replacingOccurrences(of: #""sequence":1,"#, with: "\"sequence\":\(UInt64.max),")
        XCTAssertNotEqual(last, text, "the encoding names the sequence as expected")
        var decoded = try RouteJournal.decode(dfSlice(Array(last.utf8)))
        XCTAssertEqual(decoded.entries.last?.sequence, UInt64.max)
        XCTAssertThrowsError(try decoded.record(DFJournal.dns, prior: nil, applied: DFJournal.resolvers)) {
            XCTAssertEqual($0 as? RouteJournalError, .sequenceNotIncreasing(UInt64.max))
        }
        XCTAssertEqual(decoded.entries.count, 1, "nothing was recorded")
        XCTAssertEqual(decoded.plan(for: .intentional, observed: ObservedNetworkState()).steps.count, 0)

        let below = text.replacingOccurrences(of: #""sequence":1,"#, with: "\"sequence\":\(UInt64.max - 1),")
        var almost = try RouteJournal.decode(Data(below.utf8))
        XCTAssertEqual(try almost.record(DFJournal.dns, prior: nil, applied: DFJournal.resolvers).sequence, UInt64.max)
        XCTAssertEqual(try RouteJournal.decode(try almost.encode()), almost)
    }

    func testRouteJournalDecoderRefusesEachStructuralFault() throws {
        let sample = try DFJournal.sample()
        let entries = try sample.entries.map { try DFJournal.json($0) }
        XCTAssertEqual(try RouteJournal.decode(DFJournal.wire(entries)), sample, "the hand-built layout is the real one")
        XCTAssertEqual(try RouteJournal.decode(dfSlice([UInt8](try sample.encode()))), sample)

        func expect(_ data: Data, _ error: RouteJournalError, _ note: String) {
            XCTAssertEqual(dfOutcome { try RouteJournal.decode(data) }, dfFailure(error), note)
            XCTAssertEqual(dfOutcome { try RouteJournal.decode(dfSlice([UInt8](data))) }, dfFailure(error), note)
        }
        expect(DFJournal.wire(entries, version: "2"), .unsupportedVersion(2), "version 2")
        expect(DFJournal.wire(entries, version: "-1"), .unsupportedVersion(-1), "version -1")
        expect(DFJournal.wire(entries, version: #""1""#), .malformed, "version as text")
        expect(DFJournal.wire(entries, version: "1.5"), .malformed, "fractional version")
        expect(DFJournal.wire(entries, version: "99999999999999999999"), .malformed, "version past Int")
        expect(DFJournal.wire(entries, format: #""topspot.other""#), .malformed, "other format")
        expect(DFJournal.wire(entries, policy: #""sometimes""#), .malformed, "unknown policy")
        expect(Data("[]".utf8), .malformed, "not an object")
        expect(Data(), .malformed, "empty")
        expect(DFJournal.wire([entries[0], entries[0]]), .sequenceNotIncreasing(1), "repeated sequence")
        expect(DFJournal.wire([entries[1], entries[0]]), .sequenceNotIncreasing(1), "decreasing sequence")
        expect(DFJournal.wire([entries[0].replacingOccurrences(of: #""sequence":1,"#, with: #""sequence":0,"#)]),
               .sequenceNotIncreasing(0), "sequence 0")

        // Field faults in the third entry (DNS, sequence 3), each replacing a known value text.
        let dnsEntry = entries[2]
        let resolversText = try DFJournal.json(DFJournal.resolvers)
        let routeText = try DFJournal.json(DFJournal.utun)
        let tooManyText = try DFJournal.json(JournalValue.resolvers(Array(repeating: "192.0.2.9", count: 17)))
        let faults: [(String, String, RouteJournalError)] = [
            (#""com.example.topspot.tunnel""#, #""bad service;""#, .invalidTarget(3)),
            ("192.0.2.53", "192.0.2.256", .invalidValue(3)),
            (resolversText, routeText, .valueMismatch(3)),
            (resolversText, tooManyText, .invalidValue(3)),
        ]
        for (from, to, error) in faults {
            let broken = dnsEntry.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(broken, dnsEntry, "the entry holds \(from)")
            expect(DFJournal.wire([entries[0], entries[1], broken]), error, "\(from) -> \(to)")
        }

        // The entry bound: 1024 entries load, 1025 are refused.
        var full = RouteJournal()
        for index in 0..<RouteJournal.maximumEntries {
            try full.record(index % 2 == 0 ? DFJournal.v4Low : DFJournal.v6Low, prior: nil, applied: DFJournal.utun)
        }
        XCTAssertThrowsError(try full.record(DFJournal.dns, prior: nil, applied: nil)) {
            XCTAssertEqual($0 as? RouteJournalError, .tooManyEntries(RouteJournal.maximumEntries + 1))
        }
        var fullEntries = try full.entries.map { try DFJournal.json($0) }
        XCTAssertEqual(try RouteJournal.decode(DFJournal.wire(fullEntries, policy: #""restoreOrdinaryNetworking""#)), full)
        let extra = fullEntries[fullEntries.count - 1].replacingOccurrences(
            of: "\"sequence\":\(RouteJournal.maximumEntries),", with: "\"sequence\":\(RouteJournal.maximumEntries + 1),")
        XCTAssertNotEqual(extra, fullEntries[fullEntries.count - 1])
        fullEntries.append(extra)
        expect(DFJournal.wire(fullEntries), .tooManyEntries(RouteJournal.maximumEntries + 1), "1025 entries")
    }

    func testRouteJournalMutationsAreDeterministicAndStayUsable() throws {
        let sample = [UInt8](try DFJournal.sample().encode())
        let empty = [UInt8](try RouteJournal().encode())
        let corpus = [sample, empty]
        var source = DFSource(seed: 0xDF_10_42)
        var accepted = 0
        for iteration in 0..<1_500 {
            let input = source.mutateAny(corpus)
            let whole = dfOutcome { try RouteJournal.decode(Data(input)) }
            XCTAssertEqual(whole, dfOutcome { try RouteJournal.decode(dfSlice(input)) }, "iteration \(iteration)")
            switch whole {
            case .failure(let reason):
                XCTAssertFalse(reason.isEmpty)
            case .value(var journal):
                accepted += 1
                XCTAssertLessThanOrEqual(journal.entries.count, RouteJournal.maximumEntries)
                XCTAssertEqual(zip(journal.entries, journal.entries.dropFirst()).filter { $0.0.sequence >= $0.1.sequence }.count, 0)
                XCTAssertEqual(try RouteJournal.decode(try journal.encode()), journal, "iteration \(iteration)")
                for reason in [DisconnectReason.intentional, .unexpectedFailure, .crashRecovery] {
                    let plan = journal.plan(for: reason, observed: ObservedNetworkState())
                    _ = journal.remaining(after: plan, failed: Set(journal.ownedTargets))
                }
                // Recording on a loaded journal either succeeds or is refused; it never traps.
                do {
                    try journal.record(DFJournal.proxy, prior: nil, applied: DFJournal.socks)
                } catch {
                    XCTAssertNotNil(error as? RouteJournalError, "iteration \(iteration)")
                }
            }
        }
        XCTAssertGreaterThan(accepted, 0)
    }

    // MARK: TraceReport screening

    /// Screening counts every non-empty line once, accepts only lines that pass on their own,
    /// and is deterministic; analysis, the report, the CSV and reading the CSV back never trap
    /// on what screening passes.
    func testTraceScreeningAndReportPipelineOnFuzzedLines() throws {
        var source = DFSource(seed: 0xDF_7ACE)
        let corpus = dfTraceCorpus.map { Array($0.utf8) }
        func line() -> String {
            switch source.below(6) {
            case 0: return dfText(source.bytes(upTo: 47))
            case 1: return dfText(source.mutateAny(corpus))
            case 2: return dfText(source.mutateAny(corpus))
            default: return source.pick(dfTraceCorpus)
            }
        }
        var records: [TraceReport.TrialRecord] = []
        for trial in 0..<60 {
            let client = (0..<(4 + source.below(14))).map { _ in line() }.joined(separator: source.below(4) == 0 ? "\r\n" : "\n")
            let gateway = source.below(3) == 0 ? nil : (0..<(1 + source.below(8))).map { _ in line() }.joined(separator: "\n")

            let screened = TraceReport.screen(jsonLines: client)
            XCTAssertEqual(screened, TraceReport.screen(jsonLines: client), "trial \(trial): deterministic")
            let accepted = screened.acceptedJSONLines.isEmpty ? []
                : screened.acceptedJSONLines.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            XCTAssertEqual(accepted.count + screened.rejectedCount, screened.lineCount, "trial \(trial)")
            for acceptedLine in accepted {
                XCTAssertNil(TraceReport.rejectionReason(forLine: acceptedLine), "trial \(trial): \(acceptedLine)")
            }

            let result = TraceReport.analyzeTrial(clientJSONLines: client, gatewayJSONLines: gateway,
                                                  offset: source.below(4) == 0 ? Double.nan : nil)
            XCTAssertFalse(TraceReport.markdown(result).isEmpty)
            let csv = TraceReport.csv(result)
            do {
                records.append(try TraceReport.parseCSV(csv))
            } catch {
                XCTAssertNotNil(error as? TraceReport.CSVError, "trial \(trial): \(error)")
            }
            for _ in 0..<3 {
                let damaged = dfText(source.mutate(Array(csv.utf8), corpus: [Array(csv.utf8)]))
                do {
                    records.append(try TraceReport.parseCSV(damaged))
                } catch {
                    XCTAssertNotNil(error as? TraceReport.CSVError, "trial \(trial): \(error)")
                }
            }
        }
        XCTAssertFalse(TraceReport.summaryMarkdown(TraceReport.pool(records)).isEmpty)
        XCTAssertFalse(records.isEmpty, "some trials must still read back")
    }
}
