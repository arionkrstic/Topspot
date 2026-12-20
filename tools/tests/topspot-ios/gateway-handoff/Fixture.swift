import Foundation
import Dispatch

enum FixtureLogLevel { case info }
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
    func accept(_ stream: MuxStream) {
        lock.withLock { count += 1 }
        echo(on: stream)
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
func wire(_ kind: TransportKind) -> (RecordByteStream, RecordByteStream) {
    let client = RecordByteStream(sendRecord: { data in
        DispatchQueue.main.async { fragments(data) { phone.bytes($0, on: kind) } }
        return true
    }, closeLink: {})
    let gateway = RecordByteStream(sendRecord: { data in fragments(data) { client.deliver($0) }; return true },
                                   closeLink: {})
    return (client, gateway)
}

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
phone.install(.bluetooth, next.1) { positions in
    guard let states = try? ResumeRecord.decode(positions) else {
        require(false, "gateway did not send a real positions record"); return
    }
    mac.resume(on: next.0, peerStreams: states.map(\.muxState)) { states in
        let answer = try! ResumeRecord.encode(states.map(StreamPosition.init))
        DispatchQueue.main.async { phone.bytes(answer, on: .bluetooth) }
    }
}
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
