// Linux-only test adapter, shared by local-admission and cross-boundary fixtures.
// The client side is real IPv4 loopback TCP; Apple Network.framework itself does not run.
import Foundation
import Glibc

enum FixtureError: Error { case closed }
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
