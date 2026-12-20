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
    func cancel() { _ = Glibc.shutdown(fd, Int32(SHUT_RDWR)) }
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
    let mode: String
    init(_ mode: String) { self.mode = mode }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        var data = data ?? Data()
        for frame in (try? MuxFrame.parse(&data)) ?? [] {
            if frame.kind == .open { opened += 1 }
            if frame.kind == .data, mode == "one" || mode == "healthy" {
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
let client = NWConnection(fd), peer = Peer(mode)
let q = DispatchQueue(label: "fixture.mux")
let mux = Mux(transport: peer, isOpener: true, queue: q, resumable: true)
mux.start()
q.sync {}
if mode == "suspended" {
    q.sync { peer.onTerminated?(FixtureError.closed) }
    q.sync {}
    precondition(mux.isSuspended)
}
#if FIXTURE_BASELINE
let proxy = LocalProxy(port: 0)
#else
let proxy = LocalProxy(port: 0, greetingTimeout: .milliseconds(150))
#endif
proxy.mux = mux
proxy.endpoint.onConnection?(client)
print("READY"); fflush(stdout)
while let command = readLine() {
    if command == "STATS" {
        let n = q.sync { peer.opened }, c = proxy.counters
        print("STATS \(n) \(c.openConnections) \(c.bytesUp) \(c.bytesDown)")
        fflush(stdout)
    } else if command == "STOP" { proxy.stop() }
    else if command == "END" { exit(0) }
}
