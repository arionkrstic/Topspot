import Foundation
import Dispatch

enum FixtureLogLevel { case info, warning, debug }
func ptLog(_ level: FixtureLogLevel, _ message: @autoclosure () -> String) {}
enum TransportKind: Hashable { case bluetooth, peerWiFi, usb }
struct GatewayMachineStandIn { var client: Int? = 1 }
struct IdentityStandIn { let sessionHash = Data(repeating: 0, count: 32) }
enum Trace { case resume(streams: Int) }
final class Link { let send: (Data) -> Void; init(_ send: @escaping (Data) -> Void) { self.send = send } }

// No SOCKS simulation: a tiny echo handler accepts or rejects real mux streams.
// The checker compares every application byte, EOF, and number of handler lifetimes.
final class EchoSink: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var admissions: Int { lock.withLock { count } }
    var perform: ((MuxStream) -> Void)?
    func accept(_ stream: MuxStream) {
        lock.withLock { count += 1 }
        if let perform { perform(stream) } else { echo(on: stream) }
    }
    private func echo(on stream: MuxStream) {
        stream.receive(maximumLength: 701) { [self] bytes, eof, error in
            guard error == nil else { return }
            if let bytes = bytes, !bytes.isEmpty {
                stream.send(bytes, isComplete: false) { error in if error == nil { self.echo(on: stream) } }
            } else if eof {
                stream.send(nil, isComplete: true) { _ in }
            }
        }
    }
}

final class Phone: @unchecked Sendable {
    var gateway = GatewayMachineStandIn(), secure: IdentityStandIn? = IdentityStandIn(), running = true
    var controlConnected = true
    var mux: Mux?, muxOwner: Int?, muxTransport: TransportKind?, awaitingResume: TransportKind?
    var streams = [TransportKind: RecordByteStream](), dataLinks = [TransportKind: Link]()
    let muxQueue = DispatchQueue(label: "fixture.production.gateway.mux"), socks = EchoSink()
    var resumes: [Int] = [], failures: [TransportKind] = []
    func sendBluetoothData(_ data: Data) { dataLinks[.bluetooth]?.send(data) }
    func record(_ event: Trace) { if case .resume(let n) = event { resumes.append(n) } }
    func linkFailed(_ kind: TransportKind) { failures.append(kind); detach(kind) }
    func install(_ kind: TransportKind, _ stream: RecordByteStream, sendResume: @escaping (Data) -> Void) {
        streams[kind] = stream; dataLinks[kind] = Link(sendResume); startMux(on: kind)
    }
    func drop(_ kind: TransportKind) { detach(kind) }
    func stop() { running = false; endMux() }
    func bytes(_ bytes: Data, on kind: TransportKind) { deliver(bytes, on: kind) }
    // PRODUCTION MUX METHODS
    // PRODUCTION DELIVER
}

func require(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { print("FAIL: " + message); exit(1) }
}
func awaitUntil(_ message: String, _ ready: () -> Bool) {
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while !ready(), ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
    }
    require(ready(), message)
}
/// Every Mux frame is split across record deliveries, including its 7-byte header.
func fragments(_ bytes: Data, deliver: (Data) -> Void) {
    var i = bytes.startIndex
    let pieces = [1, 4, 307, 997]
    var part = 0
    while i < bytes.endIndex {
        let j = min(bytes.endIndex, i + pieces[min(part, pieces.count - 1)])
        deliver(Data(bytes[i..<j])); i = j; part += 1
    }
}

final class Receipt: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data(), done = false, failed = false
    func scan(_ stream: MuxStream) {
        stream.receive(maximumLength: 1319) { [self] data, eof, error in
            lock.lock()
            if let data { bytes.append(data) }
            if eof { done = true }; if error != nil { failed = true }
            lock.unlock()
            if !eof, error == nil { scan(stream) }
        }
    }
    var state: (Data, Bool, Bool) {
        lock.lock(); defer { lock.unlock() }; return (bytes, done, failed)
    }
}
func counterData(_ n: Int, offset: Int) -> Data {
    Data((offset..<(offset+n)).map { UInt8(truncatingIfNeeded: $0 &* 131 ^ ($0 >> 8)) })
}

let phone = Phone()
let macQueue = DispatchQueue(label: "fixture.production.client.mux")
var mac: Mux!
// Adapter wires deliver only to their own generation, on the queues used by actual callers.
// A skipped generation is deliberate link retirement, not a synthetic successful send.
func wire(_ kind: TransportKind, for phone: Phone = phone) -> (RecordByteStream, RecordByteStream) {
    let client = RecordByteStream(sendRecord: { data in
        DispatchQueue.main.async { fragments(data) { phone.bytes($0, on: kind) } }
        return true
    }, closeLink: {})
    let gateway = RecordByteStream(sendRecord: { data in fragments(data) { client.deliver($0) }; return true },
                                   closeLink: {})
    return (client, gateway)
}

func rebind(_ kind: TransportKind, _ next: (RecordByteStream, RecordByteStream), phone: Phone, mac: Mux) {
    phone.install(kind, next.1) { positions in
        guard let states = try? ResumeRecord.decode(positions) else {
            require(false, "gateway did not send a real positions record"); return
        }
        mac.resume(on: next.0, peerStreams: states.map(\.muxState)) { states in
            let answer = try! ResumeRecord.encode(states.map(StreamPosition.init))
            DispatchQueue.main.async { phone.bytes(answer, on: kind) }
        }
    }
}

// FIXTURE SCENARIOS
let first = wire(.peerWiFi)
phone.install(.peerWiFi, first.1) { _ in require(false, "fresh stream sent resume positions") }
mac = Mux(transport: first.0, isOpener: true, queue: macQueue, sessionID: phone.mux!.sessionID, resumable: true)
mac.start()
let application = mac.open(port: MuxSession.socksPort), receipt = Receipt()
receipt.scan(application)
let prefix = counterData(192_743, offset: 0), suffix = counterData(147_059, offset: 192_743)
application.send(prefix, isComplete: false) { require($0 == nil, "prefix not accepted") }
awaitUntil("prefix crossed both multiplexers with exact bytes", { receipt.state.0.count >= prefix.count })
require(receipt.state.0 == prefix && phone.socks.admissions == 1, "first transfer/handler mismatch")

// Current control proof disappears while the existing path remains in grace. Existing
// application bytes may still flow. A new ordinary application arriving now gets an
// explicit stream failure, not a new handler and not an indefinite wait.
phone.controlConnected = false
let duringGrace = mac.open(port: MuxSession.socksPort), denied = Receipt()
denied.scan(duringGrace)
duringGrace.send(Data([1]), isComplete: true) { _ in }
awaitUntil("new open in grace neither responded nor failed", { denied.state.1 })
require(denied.state.2 && denied.state.0.isEmpty && phone.socks.admissions == 1,
        "new handler opened during control-loss grace")
let inGrace = counterData(107, offset: prefix.count)
application.send(inGrace, isComplete: false) { require($0 == nil, "existing stream closed during grace") }
awaitUntil("existing transfer stalled in grace", { receipt.state.0.count >= prefix.count + inGrace.count })
require(receipt.state.0 == prefix + inGrace, "existing stream corrupted during grace")
phone.controlConnected = true

// Both ends lose their old synthetic link. A multi-window write and FIN queued in the
// outage must reach the original open handler, once, through the new record transport.
phone.drop(.peerWiFi); first.0.terminate(DataLinkClosed())
awaitUntil("both ends actually suspended", { phone.mux?.isSuspended == true && mac.isSuspended })
application.send(suffix, isComplete: true) { require($0 == nil, "queued data not accepted") }
macQueue.sync {}
let next = wire(.bluetooth)
rebind(.bluetooth, next, phone: phone, mac: mac)
awaitUntil("handoff did not deliver exact EOF", { receipt.state.1 })
let result = receipt.state
require(!result.2 && result.0 == prefix + inGrace + suffix, "handoff lost or duplicated bytes")
require(phone.socks.admissions == 1 && phone.resumes == [1] && phone.failures.isEmpty,
        "handoff reopened handler, lost its one stream or reported failure")

// A genuinely new open may be admitted once the current control is proven again.
let afterProof = mac.open(port: MuxSession.socksPort), proofReceipt = Receipt()
proofReceipt.scan(afterProof)
afterProof.send(Data([9, 8, 7]), isComplete: true) { require($0 == nil, "open after authentication failed") }
awaitUntil("new open after proof did not return", { proofReceipt.state.1 })
require(!proofReceipt.state.2 && proofReceipt.state.0 == Data([9, 8, 7]) && phone.socks.admissions == 2,
        "reauthentication did not restore admission")

// Queue a legitimate OPEN on the retiring mux while main is busy. Real mux queue work is
// held across endMux; handling those queued bytes must not create an orphan handler.
let ending = phone.mux!
let rejected = MuxFrame(.open, stream: 101, payload: withUnsafeBytes(of: MuxSession.socksPort.bigEndian) { Data($0) })
ending.queue.suspend()
phone.bytes(rejected.encoded, on: .bluetooth)
phone.stop()
ending.queue.resume()
ending.queue.sync {}
var drained = false
DispatchQueue.main.async { drained = true }
awaitUntil("deferred closure drain", { drained })
require(phone.socks.admissions == 2 && phone.mux == nil, "terminal OPEN dispatched after stop")
mac.close()
print("PASS: production gateway preserves existing stream in grace, rejects new admission until proof; 339909 exact bytes with EOF through two real muxes; retired OPEN refused")

// An entirely fresh paired-transport stand-in. Unlike the echo case above, this side
// runs production SOCKS5Server.accept, Session.start, exact-length reads, writes and
// readGreeting. We stop at the request boundary (not CONNECT or Internet evidence).
let greetingPhone = Phone(), parser = SOCKS5Server()
greetingPhone.socks.perform = { parser.accept($0) }
let gw = wire(.usb, for: greetingPhone)
greetingPhone.install(.usb, gw.1) { _ in require(false, "unexpected greeting-session handoff") }
let gc = Mux(transport: gw.0, isOpener: true, queue: macQueue,
             sessionID: greetingPhone.mux!.sessionID, resumable: true)
gc.start()
let tail = Data([0xa9, 0x37])
for (n, writes) in [[Data([5]), Data([1]), Data([0]) + tail],
                     [Data([5, 1, 0]) + tail]].enumerated() {
    let s = gc.open(port: MuxSession.socksPort), r = Receipt()
    r.scan(s)
    for p in writes { s.send(p, isComplete: false) { require($0 == nil, "partial write") } }
    awaitUntil("real parser did not reply", { r.state.0.count == 2 && parser.prefixes.count == n + 1 })
    require(r.state.0 == Data([5, 0]) && !r.state.2 && parser.prefixes[n] == tail,
            "wrong greeting reply or lost following bytes")
    s.cancel()
    awaitUntil("accepted session not released", { parser.activeSessions == 0 })
}
let offer = gc.open(port: MuxSession.socksPort), refused = Receipt()
refused.scan(offer)
offer.send(Data([5, 1, 2]), isComplete: false) { _ in }
awaitUntil("unoffered no-auth incorrectly negotiated", { refused.state.1 })
require(refused.state.0 == Data([5, 0xff]), "unacceptable method response missing")
awaitUntil("refused session not released", { parser.activeSessions == 0 })

let short = gc.open(port: MuxSession.socksPort), half = Receipt()
half.scan(short)
short.send(Data([5]), isComplete: true) { _ in }
awaitUntil("premature EOF not closed", { half.state.1 && parser.activeSessions == 0 })
require(half.state.0.isEmpty, "partial greeting got success")

let stalled = gc.open(port: MuxSession.socksPort), expired = Receipt()
expired.scan(stalled)
awaitUntil("production handshake watchdog not armed", { parser.activeSessions == 1 })
awaitUntil("production handshake watchdog did not release stalled session", { expired.state.1 && parser.activeSessions == 0 })
require(expired.state.0.isEmpty && parser.prefixes.count == 2, "expired greeting reported progress")
gc.close(); greetingPhone.stop()
print("PASS: production SOCKS registration and greeting: fragmented/coalesced, method refusal, short EOF and watchdog cleanup; no CONNECT/egress")

// Stage-specific normal radio churn: move the stream after the production parser's
// first byte read, not before OPEN or after the greeting has already been answered.
final class ReadMarker: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var bytes: Int { lock.withLock { count } }
    func add(_ n: Int) { lock.withLock { count += n } }
}
final class Marked: ByteStream, @unchecked Sendable {
    let base: ByteStream, marker: ReadMarker
    init(_ base: ByteStream, _ marker: ReadMarker) { self.base = base; self.marker = marker }
    var onTerminated: (@Sendable (Error?) -> Void)? {
        get { base.onTerminated }
        set { base.onTerminated = newValue }
    }
    func cancel() { base.cancel() }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        base.receive(maximumLength: maximumLength) { [marker] data, eof, error in
            if let data { marker.add(data.count) }; completion(data, eof, error)
        }
    }
    func send(_ bytes: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        base.send(bytes, isComplete: isComplete, completion: completion)
    }
}
let cutoverPhone = Phone(), cutoverServer = SOCKS5Server(handshakeTimeout: 5), marker = ReadMarker()
cutoverPhone.socks.perform = { cutoverServer.accept(Marked($0, marker)) }
let before = wire(.peerWiFi, for: cutoverPhone)
cutoverPhone.install(.peerWiFi, before.1) { _ in require(false, "expected a fresh session") }
let cutoverClient = Mux(transport: before.0, isOpener: true, queue: macQueue,
                        sessionID: cutoverPhone.mux!.sessionID, resumable: true)
cutoverClient.start()
let midway = cutoverClient.open(port: MuxSession.socksPort), greeting = Receipt()
greeting.scan(midway)
midway.send(Data([5]), isComplete: false) { require($0 == nil, "initial greeting byte not accepted") }
awaitUntil("gateway parser did not read first byte", { marker.bytes == 1 })
require(greeting.state.0.isEmpty, "greeting answered before methods were offered")
cutoverPhone.drop(.peerWiFi); before.0.terminate(DataLinkClosed())
awaitUntil("greeting test did not reach two suspended muxes", { cutoverClient.isSuspended && cutoverPhone.mux?.isSuspended == true })
midway.send(Data([1, 0]) + tail, isComplete: false) { require($0 == nil, "remaining greeting not accepted") }
macQueue.sync {}
let after = wire(.bluetooth, for: cutoverPhone)
rebind(.bluetooth, after, phone: cutoverPhone, mac: cutoverClient)
awaitUntil("partial greeting did not complete across handoff", { greeting.state.0.count >= 2 && !cutoverServer.prefixes.isEmpty })
require(greeting.state.0 == Data([5, 0]) && !greeting.state.2 && cutoverServer.prefixes == [tail]
        && marker.bytes == 5 && cutoverPhone.socks.admissions == 1 && cutoverServer.activeSessions == 1,
        "greeting was lost, duplicated or a second handler answered")
midway.cancel()
awaitUntil("handed-off SOCKS session not released", { cutoverServer.activeSessions == 0 })
cutoverClient.close(); cutoverPhone.stop()
print("PASS: active SOCKS parser consumed exactly one byte before link loss; 05 00 and intact next bytes after resume without a second handler")
