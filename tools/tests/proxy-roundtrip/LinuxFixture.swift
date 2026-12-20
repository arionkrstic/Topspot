// Test-only portability adapters. The Python runner compiles this with the
// unchanged logic of LocalProxy, Splice and Mux. Not an Apple SDK or radio test.
import Foundation
import Glibc

enum FixtureError: Error { case closed }
enum FixtureLevel { case info }
func ptLog(_ level: FixtureLevel, _ message: String) {}
enum MuxSession { static let socksPort: UInt16 = 7890 }

final class NWConnection: @unchecked Sendable {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    private let lock = NSLock()
    private var cancellations = 0
    var cancelCount: Int { lock.withLock { cancellations } }
    func cancel() {
        lock.withLock { cancellations += 1 }
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
    }
    deinit { _ = Glibc.close(fd) }
}
final class LoopbackProxyListener {
    var onConnection: ((NWConnection) -> Void)?
    init(port: UInt16) {}
    func stop() {}
}
final class ConnectionStream: ByteStream, @unchecked Sendable {
    let c: NWConnection
    let reader = DispatchQueue(label: "test.reader")
    let writer = DispatchQueue(label: "test.writer")
    var onTerminated: (@Sendable (Error?) -> Void)?
    init(_ c: NWConnection, queue: DispatchQueue) { self.c = c }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        reader.async { [self] in
            var buf = [UInt8](repeating: 0, count: maximumLength)
            let n = Glibc.recv(c.fd, &buf, maximumLength, 0)
            completion(n > 0 ? Data(buf.prefix(n)) : nil, n == 0, n < 0 ? FixtureError.closed : nil)
        }
    }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        writer.async { [self] in
            // The fixture only sends one- or two-byte replies; reject a
            // short write rather than asserting success for unsent bytes.
            if let data, !data.isEmpty {
                let n = data.withUnsafeBytes { Glibc.send(c.fd, $0.baseAddress!, $0.count, Int32(MSG_NOSIGNAL)) }
                if n != data.count { return completion(FixtureError.closed) }
            }
            if isComplete { _ = Glibc.shutdown(c.fd, Int32(SHUT_WR)) }
            completion(nil)
        }
    }
    func cancel() { c.cancel() }
}

// Synthetic peer. It observes production mux frames and can hold a reply,
// send one byte, send both or suspend. It is not an implementation of SOCKS.
final class Peer: ByteStream, @unchecked Sendable {
    var onTerminated: (@Sendable (Error?) -> Void)?
    var reader: (@Sendable (Data?, Bool, Error?) -> Void)?
    var buffered = Data()
    var opened = 0
    var lastID: UInt32?
    let mode: String
    let queue: DispatchQueue
    init(_ mode: String, queue: DispatchQueue) { self.mode = mode; self.queue = queue }
    func reply(_ data: Data, for id: UInt32) {
        buffered.append(MuxFrame(.data, stream: id, payload: data).encoded)
        pump()
    }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        var data = data ?? Data()
        for frame in (try? MuxFrame.parse(&data)) ?? [] {
            if frame.kind == .open { opened += 1; lastID = frame.stream }
            if frame.kind == .data, mode.hasPrefix("delay:"),
               let ms = Int(mode.dropFirst(6)) {
                if frame.payload == Data([0x3f]) { reply(Data([0x21]), for: frame.stream) }
                else {
                    // Deliver the second method byte close to the local deadline.
                    reply(Data([5]), for: frame.stream)
                    queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { [self] in
                        reply(Data([0]), for: frame.stream)
                    }
                }
            } else if frame.kind == .data,
                      mode == "one" || mode == "healthy" || mode == "preconnect" || (mode == "budget" && (frame.stream == 1 || frame.stream >= 9)) {
                for byte: UInt8 in frame.payload == Data([0x3f]) ? [0x21] : mode == "one" ? [5] : [5, 0] {
                    buffered.append(MuxFrame(.data, stream: frame.stream, payload: Data([byte])).encoded)
                }
                pump()
            }
        }
        completion(nil)
    }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        reader = completion
        pump()
    }
    private func pump() {
        guard let reader, !buffered.isEmpty else { return }
        self.reader = nil
        let data = buffered
        buffered = Data()
        reader(data, false, nil)
    }
    func cancel() { reader = nil }
}

let mode = CommandLine.arguments[1], fd = Int32(CommandLine.arguments[2])!
let q = DispatchQueue(label: "fixture.mux")
let client = NWConnection(fd), peer = Peer(mode, queue: q)
let clients = [client] + CommandLine.arguments.dropFirst(3).map { NWConnection(Int32($0)!) }
let mux = Mux(transport: peer, isOpener: true, queue: q, resumable: true)
mux.start()
q.sync {}
let releaseAllocation = DispatchSemaphore(value: 0)
if mode == "drop-at-open" || mode == "registration" {
    // Admit on the local queue while an already-enqueued transport loss waits
    // ahead of allocation on the mux queue. No timing race needed.
    q.async { _ = releaseAllocation.wait(timeout: .now() + 3) }
    if mode == "drop-at-open" { mux.interruptForTesting() }
}
if mode == "suspended" {
    q.sync { peer.onTerminated?(FixtureError.closed) }
    q.sync {}
    precondition(mux.isSuspended)
}
#if FIXTURE_BASELINE
let proxy = LocalProxy(port: 0)
#else
final class TraceCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LocalProxy.Phase] = []
    func note(_ event: LocalProxy.Phase) { lock.withLock { events.append(event) } }
    // No raw ID is printed. This fixture uses one originating Mac stream;
    // compare privately to the mux ID observed by the synthetic peer.
    func result(_ peerID: UInt32?) -> String {
        let e = lock.withLock { events }
        guard !e.isEmpty, e.first?.stage == .accepted,
              Set(e.map(\.generation)).count == 1, Set(e.map(\.admission)).count == 1,
              e.compactMap(\.stream) == (peerID.map { [$0] } ?? []),
              zip(e, e.dropFirst()).allSatisfy({ $0.elapsedNanos <= $1.elapsedNanos })
        else { return "INVALID" }
        return e.map { $0.stage.rawValue }.joined(separator: " ")
    }
}
let trace = TraceCheck()
let ms = (mode == "budget") ? 650 : ((mode == "handoff" || mode == "drop-at-open") ? 1500 : 150)
let proxy = LocalProxy(port: 0, greetingTimeout: .milliseconds(ms),
                       maximumPendingGreetings: mode == "budget" ? 3 : 128,
                       registrationTimeout: .milliseconds(mode == "registration" ? 80 : 1000),
                       firstByteTimeout: .milliseconds(500), observe: { trace.note($0) })
#endif
proxy.mux = mux
proxy.endpoint.onConnection?(client)
print("READY"); fflush(stdout)
var deferredRead: (@Sendable (Data?, Bool, Error?) -> Void)?
while let command = readLine() {
    if mode == "registration", command == "UNBLOCK" {
        releaseAllocation.signal(); q.sync {}
        print("UNBLOCKED"); fflush(stdout)
    }
    if mode == "budget" {
        if command.hasPrefix("ACCEPT "), let index = Int(command.dropFirst(7)), clients.indices.contains(index) {
            proxy.endpoint.onConnection?(clients[index]); print("SCHEDULED"); fflush(stdout)
        }
        if command == "CANCELS" {
            print(clients.map { String($0.cancelCount) }.joined(separator:" ")); fflush(stdout)
        }
    }
    if mode == "drop-at-open", command == "RELEASE" {
        let end = DispatchTime.now() + .milliseconds(500)
        while proxy.counters.openConnections == 0, DispatchTime.now() < end { usleep(1000) }
        let admitted = proxy.counters.openConnections == 1
        releaseAllocation.signal(); q.sync {}
        print(admitted && mux.isSuspended ? "RELEASED" : "INVALID"); fflush(stdout)
    }
    if mode == "handoff" {
        switch command {
        case "DROP":
            q.sync {
                deferredRead = peer.reader
                peer.onTerminated?(FixtureError.closed)
            }
            q.sync {}
            print(mux.isSuspended && deferredRead != nil ? "SUSPENDED" : "INVALID"); fflush(stdout)
        case "LATE":
            q.sync {
                // The transport callback was already enqueued before cancellation:
                // simulate it arriving after its loss notification, during the gap.
                let bytes = MuxFrame(.data, stream: peer.lastID!, payload: Data([5, 0])).encoded
                deferredRead?(bytes, false, nil); deferredRead = nil
            }
            q.sync {}
            print("DISPATCHED"); fflush(stdout)
        case "RESUME":
            let replacement = Peer("healthy", queue: q)
            let id = q.sync { peer.lastID! }
            mux.resume(on: replacement, peerStreams: [MuxStreamState(i: id, r: 3, f: false)])
            q.sync { replacement.reply(Data([5, 0]), for: id) }
            print("RESUMED"); fflush(stdout)
        default: break
        }
    }
    if command == "STATS" {
        mux.streamStates { states in
            let c = proxy.counters
            print("STATS \(peer.opened) \(c.openConnections) \(c.bytesUp) \(c.bytesDown) \(client.cancelCount) \(states.count)")
            fflush(stdout)
        }
    }
    #if !FIXTURE_BASELINE
    if command == "PHASE" {
        let measured = q.sync { trace.result(peer.lastID) }
        print(measured); fflush(stdout)
    }
    #endif
    if command == "STOP" { proxy.stop() }
    else if command == "END" { exit(0) }
}
