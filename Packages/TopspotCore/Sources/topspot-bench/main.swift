import Foundation
import TopspotCore
import TopspotSecurity

// topspot-bench: data-path throughput (P2.1, docs/EFFICIENCY.md). Not a test: it never runs in
// `swift test`, asserts nothing about speed and needs no device. Run it optimised:
//
//     swift run -c release --package-path Packages/TopspotCore topspot-bench [seconds-per-case]
//
// Payloads are a fixed byte pattern, so every run moves the same bytes; only the keys are fresh
// (`DeviceIdentity()`), which does not change the work per record. Each case runs for at least
// `seconds-per-case` (default 0.25) after one untimed warm-up pass, checks that every byte
// arrived, and prints one row. Numbers from a debug build are not meaningful. To compare two
// commits, use tools/bench-ab.sh, which parses this table: keep its columns as they are.

struct BenchFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let secondsPerCase: Double = {
    let arguments = CommandLine.arguments.dropFirst()
    guard let first = arguments.first else { return 0.25 }
    guard let value = Double(first), value > 0, value <= 60 else {
        FileHandle.standardError.write(Data("usage: topspot-bench [seconds-per-case, 0 < s <= 60]\n".utf8))
        exit(2)
    }
    return value
}()

func pattern(_ count: Int, seed: Int = 0) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &* 7 &+ 11) })
}

func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/// Runs `body` (one round, returning payload bytes and records moved) until the time budget is
/// spent, after one untimed warm-up round. Returns totals and elapsed seconds.
func run(_ body: () throws -> (bytes: Int, records: Int)) throws -> (bytes: Int, records: Int, seconds: Double) {
    _ = try body()
    var bytes = 0, records = 0
    let start = now()
    var elapsed = 0.0
    repeat {
        let round = try body()
        bytes += round.bytes
        records += round.records
        elapsed = now() - start
    } while elapsed < secondsPerCase
    return (bytes, records, elapsed)
}

func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
    let fill = String(repeating: " ", count: max(0, width - text.count))
    return right ? fill + text : text + fill
}

func row(_ name: String, _ parameter: String, _ result: (bytes: Int, records: Int, seconds: Double)) {
    let recordsPerSecond = Double(result.records) / result.seconds
    let megabytesPerSecond = Double(result.bytes) / result.seconds / 1_000_000
    print(pad(name, 28) + pad(parameter, 12) + pad(String(result.records), 12, right: true)
          + pad(String(format: "%.0f", recordsPerSecond), 14, right: true)
          + pad(String(format: "%.2f", megabytesPerSecond), 12, right: true))
}

/// Both directions of one data link, from a real KK handshake.
func linkPair() throws -> (client: NoiseTransport, gateway: NoiseTransport) {
    let mac = DeviceIdentity(), phone = DeviceIdentity()
    let sessionHash = pattern(32, seed: 3)
    var initiator = try SecureDataInitiator(identity: mac, peerPublicKey: phone.publicKey,
                                            sessionHash: sessionHash, transport: .peerWiFi)
    var responder = try SecureDataResponder(identity: phone, clientPublicKey: mac.publicKey,
                                            sessionHash: sessionHash, armed: .peerWiFi)
    let (reply, gateway) = try responder.accept(try initiator.start())
    return (try initiator.finish(reply), gateway)
}

/// SealedRecordCodec: encode on one end, decode on the other, one record per round.
func codecCase(size: Int) throws {
    let (client, gateway) = try linkPair()
    var encoder = SealedRecordCodec(link: client)
    var decoder = SealedRecordCodec(link: gateway)
    let payload = pattern(size)
    let result = try run {
        let records = try decoder.decode(try encoder.encode(payload))
        guard records.count == 1, records[0].count == size else { throw BenchFailure("codec lost bytes") }
        return (size, 1)
    }
    row("codec encode+decode", "\(size) B", result)
}

/// SealedRecordCodec.encode alone: one record sealed and framed per round into a new buffer, nothing
/// decoded. This is the seal path of every stream send (P2.1 sixth pass): against `noise seal` at the
/// same size it is the length prefix and the output reserved once per send instead of allocated by the
/// append, against `codec encode+decode` it leaves out the receive side.
func codecEncodeCase(size: Int) throws {
    let (client, _) = try linkPair()
    var encoder = SealedRecordCodec(link: client)
    let payload = pattern(size)
    let result = try run {
        guard try encoder.encode(payload).count == 2 + size + 16 else { throw BenchFailure("codec encode lost bytes") }
        return (size, 1)
    }
    row("codec encode", "\(size) B", result)
}

/// SealedRecordCodec with the record delivered in pieces: one record encoded per round, decoded
/// in reads of `readSize` bytes. Against `codec encode+decode` at `size` B (one read) this is the
/// cost of holding a split record; against `stream send+receive 65536/1448` it leaves out the
/// session and its 17-byte second record.
func codecSplitCase(size: Int, readSize: Int) throws {
    let (client, gateway) = try linkPair()
    var encoder = SealedRecordCodec(link: client)
    var decoder = SealedRecordCodec(link: gateway)
    let payload = pattern(size)
    let result = try run {
        let wire = try encoder.encode(payload)
        var received = 0, records = 0
        var offset = wire.startIndex
        while offset < wire.endIndex {
            let end = min(offset + readSize, wire.endIndex)
            for record in try decoder.decode(wire[offset..<end]) {
                received += record.count
                records += 1
            }
            offset = end
        }
        guard records == 1, received == size else { throw BenchFailure("codec split lost bytes") }
        return (size, 1)
    }
    row("codec encode+decode", "\(size)/\(readSize)", result)
}

/// `codec encode+decode` at `size` B, one record per read, from a decoder that has first held one
/// record split over two reads, so its scratch storage already exists when timing starts. Against
/// `codec encode+decode` at `size` B it separates the work per record from where that storage sits
/// in the heap: on a base whose one-read path does not use the scratch (before P2.1 fifth pass) a
/// gap between the two rows is the allocator's (glibc trimming the heap top and faulting it back
/// in), not the codec's. From the fifth pass on every record is opened from the scratch, and the
/// rows should match.
func codecKeptCase(size: Int) throws {
    let (client, gateway) = try linkPair()
    var encoder = SealedRecordCodec(link: client)
    var decoder = SealedRecordCodec(link: gateway)
    let payload = pattern(size)
    let first = try encoder.encode(payload)
    let half = first.startIndex + first.count / 2
    guard try decoder.decode(first[..<half]).isEmpty, try decoder.decode(first[half...]).count == 1 else {
        throw BenchFailure("codec kept lost bytes")
    }
    let result = try run {
        let records = try decoder.decode(try encoder.encode(payload))
        guard records.count == 1, records[0].count == size else { throw BenchFailure("codec kept lost bytes") }
        return (size, 1)
    }
    row("codec encode+decode", "\(size)/kept", result)
}

/// NoiseTransport alone, without record framing: `seal` only, or `seal` then `open`, one message
/// per round. Against the codec rows this splits a record's cost into sealing, opening and framing.
func noiseCase(size: Int, opening: Bool) throws {
    var (client, gateway) = try linkPair()
    let payload = pattern(size)
    let result = try run {
        let sealed = try client.seal(payload)
        if opening, try gateway.open(sealed).count != size { throw BenchFailure("noise lost bytes") }
        return (size, 1)
    }
    row(opening ? "noise seal+open" : "noise seal", "\(size) B", result)
}

/// NoiseTransport.open alone. One message is sealed once; each round opens it with a fresh copy of
/// the receiving end taken before it opened anything, so every round opens the same message at the
/// same counter, as a receiver would a replay. Nothing is sealed twice under one nonce. The copy
/// costs a few reference-count operations (compare `timer overhead`). Against `noise seal` and
/// `noise seal+open` this gives opening's cost directly instead of as a difference.
func noiseOpenCase(size: Int) throws {
    let pair = try linkPair()
    var client = pair.client
    let gateway = pair.gateway
    let sealed = try client.seal(pattern(size))
    let result = try run {
        var receiver = gateway
        guard try receiver.open(sealed).count == size else { throw BenchFailure("noise open lost bytes") }
        return (size, 1)
    }
    row("noise open", "\(size) B", result)
}

/// SecureControlInitiator.seal, then SecureControlResponder.receive: one `[kind][sealed]` control
/// message per round, the path of every BLE control message and credit grant.
func controlCase(size: Int) throws {
    let mac = DeviceIdentity(), phone = DeviceIdentity()
    var client = try SecureControlInitiator(identity: mac, peerPublicKey: phone.publicKey)
    var gateway = SecureControlResponder(identity: phone, pairedPublicKeys: [mac.publicKey])
    guard case .reply(let reply) = try gateway.receive(try client.start()), try client.receive(reply) == nil,
          client.isEstablished, gateway.isEstablished else { throw BenchFailure("control handshake") }
    let payload = pattern(size, seed: 6)
    let result = try run {
        guard case .control(let opened) = try gateway.receive(try client.seal(payload)), opened.count == size else {
            throw BenchFailure("control lost bytes")
        }
        return (size, 1)
    }
    row("control seal+receive", "\(size) B", result)
}

/// SecureStreamSession end to end: handshake once, then send and receive `size` bytes per
/// round, delivered in reads of `readSize` bytes (0: the whole output in one read).
func streamCase(size: Int, readSize: Int) throws {
    let mac = DeviceIdentity(), phone = DeviceIdentity()
    let sessionHash = pattern(32, seed: 5)
    var client = try SecureStreamSession(initiator: mac, gatewayKey: phone.publicKey,
                                         sessionHash: sessionHash, transport: .usb)
    var gateway = try SecureStreamSession(responder: phone, clientKey: mac.publicKey,
                                          sessionHash: sessionHash, armed: .usb)
    _ = try gateway.receive(client.takeOutput())
    _ = try client.receive(gateway.takeOutput())
    _ = try gateway.receive(client.takeOutput())
    guard client.isEstablished, gateway.isEstablished else { throw BenchFailure("stream handshake") }
    let payload = pattern(size, seed: 1)
    let records = (size + SealedRecordCodec.maximumPlaintext - 1) / SealedRecordCodec.maximumPlaintext
    let result = try run {
        try client.send(payload)
        let wire = client.takeOutput()
        var received = 0
        if readSize == 0 {
            for record in try gateway.receive(wire) { received += record.count }
        } else {
            var offset = wire.startIndex
            while offset < wire.endIndex {
                let end = min(offset + readSize, wire.endIndex)
                for record in try gateway.receive(wire[offset..<end]) { received += record.count }
                offset = end
            }
        }
        guard received == size else { throw BenchFailure("stream lost bytes") }
        return (size, records)
    }
    row("stream send+receive", "\(size)/\(readSize == 0 ? "all" : String(readSize))", result)
}

/// BLEFragmenter + BLEReassembler: one 4 KiB data message per round at a write length.
func framingCase(writeLength: Int) throws {
    let message = pattern(4096, seed: 2)
    var reassembler = BLEReassembler()
    var messageID: UInt8 = 0
    let result = try run {
        let fragments = try BLEFragmenter.fragments(of: message, channel: .data, messageID: messageID,
                                                    maximumWriteLength: writeLength)
        messageID &+= 1
        var delivered: Data?
        for fragment in fragments {
            if case let (_, complete)? = try reassembler.accept(fragment, now: 0) { delivered = complete }
        }
        guard delivered?.count == message.count else { throw BenchFailure("framing lost bytes") }
        return (message.count, fragments.count)
    }
    row("ble fragment+reassemble", "w=\(writeLength)", result)
}

/// The two halves of `ble fragment+reassemble` apart. `fragment`: `BLEFragmenter.fragments` of one
/// 4 KiB data message per round, the fragments then dropped. `reassemble`: the same message's
/// fragments, made once before the rounds, through one `BLEReassembler` per round.
func framingHalfCase(reassembling: Bool, writeLength: Int) throws {
    let message = pattern(4096, seed: 2)
    let prepared = try BLEFragmenter.fragments(of: message, channel: .data, messageID: 7, maximumWriteLength: writeLength)
    var reassembler = BLEReassembler()
    var messageID: UInt8 = 0
    let result = try run {
        if reassembling {
            var delivered: Data?
            for fragment in prepared {
                if case let (_, complete)? = try reassembler.accept(fragment, now: 0) { delivered = complete }
            }
            guard delivered?.count == message.count else { throw BenchFailure("reassembly lost bytes") }
            return (message.count, prepared.count)
        }
        let fragments = try BLEFragmenter.fragments(of: message, channel: .data, messageID: messageID,
                                                    maximumWriteLength: writeLength)
        messageID &+= 1
        guard fragments.count == prepared.count, fragments[fragments.count - 1].count == prepared[prepared.count - 1].count else {
            throw BenchFailure("fragmenting lost bytes")
        }
        return (message.count, fragments.count)
    }
    row(reassembling ? "ble reassemble" : "ble fragment", "w=\(writeLength)", result)
}

/// BLEFlowEndpoint pair (plaintext credit, default bounds): 4 KiB data messages from one end,
/// read at once on the other, grants flowing back. Rows count fragments as records. With
/// `peekCommit` the sender offers each fragment with `peekFragment()` and `commitFragment(_:)`, as
/// the apps' BLE adapters do, instead of `nextFragment()`.
func flowCase(writeLength: Int, peekCommit: Bool = false) throws {
    var sender = BLEFlowEndpoint(maximumWriteLength: writeLength, creditMode: .plaintext)
    var receiver = BLEFlowEndpoint(maximumWriteLength: writeLength, creditMode: .plaintext)
    let message = pattern(sender.configuration.maximumDataMessageLength, seed: 4)
    let result = try run {
        var queued = 0
        while try sender.enqueueData(message, now: 0) { queued += message.count }
        var delivered = 0, fragments = 0
        var moved = true
        while moved {
            moved = false
            while let fragment = peekCommit ? sender.peekFragment() : sender.nextFragment() {
                if peekCommit, !sender.commitFragment(fragment) { throw BenchFailure("flow commit refused") }
                moved = true
                fragments += 1
                _ = try receiver.receive(fragment, now: 0)
                while let data = receiver.readData() { delivered += data.count }
            }
            while let fragment = receiver.nextFragment() {
                moved = true
                _ = try sender.receive(fragment, now: 0)
            }
        }
        guard delivered == queued else { throw BenchFailure("flow lost bytes") }
        return (delivered, fragments)
    }
    row(peekCommit ? "ble flow peek+commit" : "ble flow send+receive", "w=\(writeLength)", result)
}

/// `BLEFlowEndpoint.receive` alone, the path both devices run for every fragment they receive:
/// one 4 KiB data message's fragments, made once before the rounds, through one receiver
/// (plaintext credit, default bounds), read at once, the grant that earns staged and dropped.
func flowReceiveCase(writeLength: Int) throws {
    var receiver = BLEFlowEndpoint(maximumWriteLength: writeLength, creditMode: .plaintext)
    let message = pattern(receiver.configuration.maximumDataMessageLength, seed: 4)
    let prepared = try BLEFragmenter.fragments(of: message, channel: .data, messageID: 3, maximumWriteLength: writeLength)
    guard receiver.nextFragment() != nil else { throw BenchFailure("flow receive: no initial grant") }
    let result = try run {
        for fragment in prepared { _ = try receiver.receive(fragment, now: 0) }
        var delivered = 0
        while let data = receiver.readData() { delivered += data.count }
        while receiver.nextFragment() != nil {}
        guard delivered == message.count else { throw BenchFailure("flow receive lost bytes") }
        return (delivered, prepared.count)
    }
    row("ble flow receive", "w=\(writeLength)", result)
}

/// The sending endpoint alone, the path a device runs for every fragment it offers the link
/// (EFFICIENCY.md, BLE send pass): per round, 4 KiB data messages until the send buffer is full
/// (default bounds: 20), one plaintext grant fragment raising credit by exactly what was queued,
/// then every fragment offered and dropped, by `nextFragment()` or, with `peekCommit`, by
/// `peekFragment()` and `commitFragment(_:)` as the apps' adapters do. Rows count fragments.
func flowSendCase(writeLength: Int, peekCommit: Bool = false) throws {
    var sender = BLEFlowEndpoint(maximumWriteLength: writeLength, creditMode: .plaintext)
    let message = pattern(sender.configuration.maximumDataMessageLength, seed: 4)
    var granted: UInt64 = 0
    var grantID: UInt8 = 0
    let result = try run {
        var queued = 0
        while try sender.enqueueData(message, now: 0) { queued += message.count }
        granted += UInt64(queued)
        let grant = try BLEFragmenter.fragments(of: BLECreditGrant(limit: granted).encoded(), channel: .control,
                                                messageID: grantID, maximumWriteLength: writeLength)
        grantID &+= 1
        for fragment in grant { _ = try sender.receive(fragment, now: 0) }
        let before = sender.metrics(now: 0).dataBytesSent
        var fragments = 0
        while let fragment = peekCommit ? sender.peekFragment() : sender.nextFragment() {
            if peekCommit, !sender.commitFragment(fragment) { throw BenchFailure("flow send commit refused") }
            fragments += 1
        }
        guard sender.metrics(now: 0).dataBytesSent - before == UInt64(queued) else {
            throw BenchFailure("flow send lost bytes")
        }
        return (queued, fragments)
    }
    row(peekCommit ? "ble flow send peek+commit" : "ble flow send", "w=\(writeLength)", result)
}

/// One `Data` append form on its own (EFFICIENCY.md, Data copy forms): each round appends the `size`
/// bytes after a 12-byte header of a `12 + size`-byte source (the shape of `SealedBox.combined`
/// after its nonce) to a new `Data` reserved for them, then checks the count and the last byte.
/// `slice`: `append(source.dropFirst(12))`, the seal's form. `rawseq`: `append(contentsOf:)` with an
/// `UnsafeRawBufferPointer`, the form P2.1 #28 tried and reverted. `ptr`: `append(_:count:)` from a
/// pointer. `array`: `append(contentsOf:)` with an `ArraySlice<UInt8>` of a `[UInt8]` copy of the
/// source (made once, outside the rounds). `lazy`: `append(contentsOf:)` with a lazy map, which is
/// neither `ContiguousBytes` nor contiguous, so it is copied element by element: what a slow form
/// costs. `byte`: one `append(_: UInt8)` per byte (`insert` → `replaceSubrange`). `copy`: a kept
/// scratch, written through `withUnsafeMutableBytes` and `copyMemory` as the codec's #22 does: no
/// allocation per round, so against `ptr` it is the allocation and free of the output.
func appendCase(form: String, size: Int) throws {
    let source = pattern(12 + size, seed: 8)
    let array = [UInt8](source)
    let last = source[source.endIndex - 1]
    var scratch = Data(count: size)
    let body: () throws -> (bytes: Int, records: Int)
    switch form {
    case "slice":
        body = {
            var output = Data(capacity: size)
            output.append(source.dropFirst(12))
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "rawseq":
        body = {
            var output = Data(capacity: size)
            source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in output.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[12...])) }
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "ptr":
        body = {
            var output = Data(capacity: size)
            source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                output.append(raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + 12, count: size)
            }
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "array":
        body = {
            var output = Data(capacity: size)
            output.append(contentsOf: array[12...])
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "lazy":
        body = {
            var output = Data(capacity: size)
            output.append(contentsOf: source.dropFirst(12).lazy.map { $0 })
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "byte":
        body = {
            var output = Data(capacity: size)
            for byte in source.dropFirst(12) { output.append(byte) }
            guard output.count == size, output[output.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    case "copy":
        body = {
            scratch.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in target.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[12...])) }
            }
            guard scratch.count == size, scratch[scratch.endIndex - 1] == last else { throw BenchFailure("append lost bytes") }
            return (size, 1)
        }
    default:
        throw BenchFailure("unknown append form \(form)")
    }
    row("data append", "\(form)/\(size)", try run(body))
}

do {
    print("topspot-bench · \(String(format: "%.2f", secondsPerCase)) s per case · records/s counts sealed records or BLE fragments")
    print(pad("case", 28) + pad("size", 12) + pad("records", 12, right: true)
          + pad("records/s", 14, right: true) + pad("MB/s", 12, right: true))
    // An empty round: what `run` itself costs per round (clock read, loop), to subtract from small records.
    let overhead = try run { (0, 1) }
    row("timer overhead", "-", overhead)
    for size in [64, 16 * 1024, SealedRecordCodec.maximumPlaintext] {
        try noiseCase(size: size, opening: false)
        try noiseCase(size: size, opening: true)
        try noiseOpenCase(size: size)
    }
    for size in [16, 1024] { try controlCase(size: size) }
    for size in [64, 1024, 16 * 1024, SealedRecordCodec.maximumPlaintext] { try codecCase(size: size) }
    for size in [64, SealedRecordCodec.maximumPlaintext] { try codecEncodeCase(size: size) }
    try codecSplitCase(size: SealedRecordCodec.maximumPlaintext, readSize: 1448)
    try codecKeptCase(size: SealedRecordCodec.maximumPlaintext)
    for (size, read) in [(1024, 0), (64 * 1024, 0), (64 * 1024, 1448), (256 * 1024, 16 * 1024)] {
        try streamCase(size: size, readSize: read)
    }
    for length in [20, 185, 512] { try framingCase(writeLength: length) }
    for length in [20, 185, 512] { try flowCase(writeLength: length) }
    for length in [20, 185, 512] {
        try framingHalfCase(reassembling: false, writeLength: length)
        try framingHalfCase(reassembling: true, writeLength: length)
    }
    try flowCase(writeLength: 185, peekCommit: true)
    for length in [20, 185, 512] { try flowReceiveCase(writeLength: length) }
    for length in [20, 185, 512] { try flowSendCase(writeLength: length) }
    try flowSendCase(writeLength: 185, peekCommit: true)
    for size in [64, SealedRecordCodec.maximumPlaintext] {
        for form in ["slice", "rawseq", "ptr", "array", "lazy", "byte", "copy"] { try appendCase(form: form, size: size) }
    }
} catch {
    FileHandle.standardError.write(Data("topspot-bench failed: \(error)\n".utf8))
    exit(1)
}
