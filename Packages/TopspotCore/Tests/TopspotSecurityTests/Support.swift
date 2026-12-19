import Crypto
import Foundation
import TopspotCore
import TopspotSecurity
import XCTest

/// A fixed X25519 private key whose 32 raw bytes are all `byte`.
func repeatedKey(_ byte: UInt8) -> Curve25519.KeyAgreement.PrivateKey {
    try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
}

/// Jitter-free randomness: always the midpoint.
struct SteadyRandom: RandomSource {
    mutating func nextUnit() -> Double { 0.5 }
}

/// `[length:2][message]`, the stream framing of a data-link handshake message or record, and its inverse.
func framed(_ message: Data) -> Data { Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message }
func unframed(_ bytes: Data) -> Data { Data(bytes.dropFirst(2)) }

/// The Mac's (initiator's) and the iPhone's (responder's) ends of a stream data link.
func streamClient(_ mac: DeviceIdentity, to phone: DeviceIdentity, session: Data,
                  _ transport: TransportKind = .peerWiFi) throws -> SecureStreamSession {
    try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey, sessionHash: session, transport: transport)
}
func streamGateway(_ phone: DeviceIdentity, from mac: DeviceIdentity, session: Data,
                   armed: TransportKind = .peerWiFi) throws -> SecureStreamSession {
    try SecureStreamSession(responder: phone, clientKey: mac.publicKey, sessionHash: session, armed: armed)
}

/// `"0a1b..."` as bytes: two hex digits a byte.
func hexData(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

/// Bytes in lower-case hex, two digits a byte; `sha256Hex` gives the SHA-256 of `data` so, to pin large outputs.
func hexString<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}
func sha256Hex(_ data: Data) -> String { hexString(SHA256.hash(data: data)) }

/// Both ends of a transport from a fixed KK handshake with empty payloads: statics 1 (client) and
/// 2 (gateway), ephemerals 3 and 4, prologue `topspot-v1` (`DataPathAllocationTests`' known answers).
func fixedKKTransports() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let prologue = Data("topspot-v1".utf8)
    var initiator = try NoiseKKHandshake(role: .initiator, localStatic: repeatedKey(1),
                                         remoteStatic: repeatedKey(2).publicKey.rawRepresentation,
                                         prologue: prologue, ephemeral: repeatedKey(3))
    var responder = try NoiseKKHandshake(role: .responder, localStatic: repeatedKey(2),
                                         remoteStatic: repeatedKey(1).publicKey.rawRepresentation,
                                         prologue: prologue, ephemeral: repeatedKey(4))
    _ = try responder.readFirst(try initiator.writeFirst())
    let (reply, gatewayEnd) = try responder.writeSecond()
    let (_, clientEnd) = try initiator.readSecond(reply)
    return (clientEnd, gatewayEnd)
}

/// Both ends of a USB data link: identities `keys` (Mac) and `keys + 1` (iPhone), ephemerals
/// `keys + 2` and `keys + 3`, session hash 32 bytes of `session`.
func fixedUSBLinks(keys first: UInt8, session byte: UInt8) throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let mac = DeviceIdentity(privateKey: repeatedKey(first)), phone = DeviceIdentity(privateKey: repeatedKey(first + 1))
    let session = Data(repeating: byte, count: 32)
    var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey, sessionHash: session,
                                            transport: .usb, ephemeral: repeatedKey(first + 2))
    var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey, sessionHash: session,
                                            armed: .usb, ephemeral: repeatedKey(first + 3))
    let (reply, gateway) = try responder.accept(try initiator.start())
    let client = try initiator.finish(reply)
    return (client, gateway)
}

/// SplitMix64 with a fixed seed: every run makes the same draws, and a failure names a
/// reproducible iteration. Nothing here reads the system random source.
struct SplitMix64 {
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
    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }
}

// MARK: - Stream receive path against a plain reference (StreamReceivePath, SmallRead, OneReadPath)

/// Sealed records, one per plaintext (each at most 65519 bytes), as they appear on the wire. Byte
/// `i` of record `n` is `i * scale + (n + skipped) * step + offset`, truncated; `after` skips that
/// many records first, to continue a link that has already sent them.
struct RecordStream {
    var wire = Data()
    var plaintexts: [Data] = []
    /// Where each record's length prefix starts in `wire`.
    var starts: [Int] = []

    init(_ sizes: [Int], link: NoiseTransport, after skipped: Int = 0, scale: Int, step: Int, offset: Int = 0) throws {
        var codec = SealedRecordCodec(link: link)
        for _ in 0..<skipped { _ = try codec.encode(Data()) }
        for (index, size) in sizes.enumerated() {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* scale &+ (index + skipped) &* step &+ offset) })
            starts.append(wire.count)
            wire.append(try codec.encode(plaintext))
            plaintexts.append(plaintext)
        }
    }

    func end(of record: Int) -> Int { record + 1 < starts.count ? starts[record + 1] : wire.count }
}

/// The decoder's contract, written plainly: the first failure is final; held plus new bytes must
/// fit the bound; the read is appended and records are parsed from the front, a length below the
/// 16-byte tag failing as soon as its two bytes are present and a record opening, with
/// `NoiseTransport.open` from a copy of its own bytes, only once complete.
struct ReferenceReader {
    private var link: NoiseTransport
    private let bound: Int
    private(set) var held: [UInt8] = []
    private var failed = false

    init(link: NoiseTransport, bound: Int) {
        self.link = link
        self.bound = bound
    }

    mutating func feed(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw NoiseError.wrongState }
        do {
            guard held.count + bytes.count <= bound else { throw NoiseError.messageTooLarge }
            held.append(contentsOf: bytes)
            var start = 0
            var records: [Data] = []
            while held.count - start >= 2 {
                let length = Int(held[start]) << 8 | Int(held[start + 1])
                guard length >= 16 else { throw NoiseError.invalidMessage }
                guard held.count - start >= 2 + length else { break }
                records.append(try link.open(Data(held[(start + 2)..<(start + 2 + length)])))
                start += 2 + length
            }
            held.removeFirst(start)
            return records
        } catch {
            failed = true
            held = []
            throw error
        }
    }
}

/// What one feed delivered.
struct ReferenceRun {
    var delivered: [Data] = []
    /// Records returned by each successful read.
    var perRead: [Int] = []
    var error: NoiseError?
    var reads = 0
    /// The most bytes the codec held after any successful read.
    var mostHeld = 0
}

/// Feeds one read to `codec` and `reference` alike and checks that both returned the same records
/// (an empty array when the reference completes none) or failed with the same error, and hold the
/// same number of bytes. Returns false at a failure, after checking that it is final and that
/// nothing is held.
func referenceRead(_ bytes: Data, _ codec: inout SealedRecordCodec, _ reference: inout ReferenceReader,
                   _ run: inout ReferenceRun, _ context: String, file: StaticString, line: UInt) -> Bool {
    let read = run.reads
    run.reads += 1
    let expected: Result<[Data], Error>
    do { expected = .success(try reference.feed(bytes)) } catch { expected = .failure(error) }
    let actual: Result<[Data], Error>
    do { actual = .success(try codec.decode(bytes)) } catch { actual = .failure(error) }
    switch (actual, expected) {
    case let (.success(got), .success(want)):
        if got != want {
            XCTFail("\(context), read \(read): \(got.count) records, reference \(want.count)", file: file, line: line)
        }
        run.delivered += got
        run.perRead.append(got.count)
    case let (.failure(got), .failure(want)):
        XCTAssertEqual(got as? NoiseError, want as? NoiseError, "\(context), read \(read)", file: file, line: line)
        run.error = got as? NoiseError
        XCTAssertEqual(codec.bufferedBytes, 0, "\(context): nothing is held after a failure", file: file, line: line)
        XCTAssertThrowsError(try codec.decode(Data()), "\(context): the failure is final", file: file, line: line) {
            XCTAssertEqual($0 as? NoiseError, .wrongState, file: file, line: line)
        }
        return false
    default:
        XCTFail("\(context), read \(read): codec \(actual), reference \(expected)", file: file, line: line)
        return false
    }
    if codec.bufferedBytes != reference.held.count {
        XCTFail("\(context), read \(read): holds \(codec.bufferedBytes), reference \(reference.held.count)",
                file: file, line: line)
    }
    run.mostHeld = max(run.mostHeld, codec.bufferedBytes)
    return true
}

/// `referenceRead` for each of `reads` in turn, stopping at the first failure.
func referenceFeed(_ reads: [Data], _ codec: inout SealedRecordCodec, _ reference: inout ReferenceReader,
                   _ context: String, file: StaticString = #filePath, line: UInt = #line) -> ReferenceRun {
    var run = ReferenceRun()
    for bytes in reads {
        guard referenceRead(bytes, &codec, &reference, &run, context, file: file, line: line) else { break }
    }
    return run
}

/// `referenceRead` over `wire` in reads of `nextSize()` bytes, stopping at the first failure.
/// Reads whose index has parity `slices` go in as slices of `wire` (a start index other than zero),
/// the others as copies starting at index 0.
func referenceFeed(_ wire: Data, slicesOn slices: Int, _ codec: inout SealedRecordCodec,
                   _ reference: inout ReferenceReader, _ context: String, file: StaticString, line: UInt,
                   nextSize: () -> Int) -> ReferenceRun {
    var run = ReferenceRun()
    var offset = wire.startIndex
    while offset < wire.endIndex {
        let end = min(offset + nextSize(), wire.endIndex)
        let bytes = run.reads % 2 == slices ? wire[offset..<end] : Data(wire[offset..<end])
        offset = end
        guard referenceRead(bytes, &codec, &reference, &run, context, file: file, line: line) else { break }
    }
    return run
}
