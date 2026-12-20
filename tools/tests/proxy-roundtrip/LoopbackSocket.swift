// Linux-only test adapter, shared by local-admission and cross-boundary fixtures.
// The client side is real IPv4 loopback TCP; Apple Network.framework itself does not run.
import Foundation
import Glibc

#if !FIXTURE_CONNECT
typealias NWConnection = FixtureSocket
#endif
enum FixtureError: Error { case closed }
class FixtureSocket: @unchecked Sendable {
    let fd: Int32
    let reader = DispatchQueue(label: "test.reader")
    let writer = DispatchQueue(label: "test.writer")
    init(_ fd: Int32) { self.fd = fd }
    private let lock = NSLock()
    private var cancellations = 0
    var cancelCount: Int { lock.withLock { cancellations } }
    func cancel() {
        lock.withLock { cancellations += 1 }
        if fd >= 0 { _ = Glibc.shutdown(fd, Int32(SHUT_RDWR)) }
    }
    deinit { if fd >= 0 { _ = Glibc.close(fd) } }
    func readSocket(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        reader.async { [self] in
            var buf = [UInt8](repeating: 0, count: maximumLength)
            var n: Int
            repeat { n = Glibc.recv(fd, &buf, maximumLength, 0) } while n < 0 && errno == EINTR
            completion(n > 0 ? Data(buf.prefix(n)) : nil, n == 0, n < 0 ? FixtureError.closed : nil)
        }
    }
    func writeSocket(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        writer.async { [self] in
            if let data, !data.isEmpty {
                let written = data.withUnsafeBytes { buf in
                    var offset = 0
                    while offset < buf.count {
                        let n = Glibc.send(fd, buf.baseAddress!.advanced(by: offset), buf.count - offset, Int32(MSG_NOSIGNAL))
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return false }
                        offset += n
                    }
                    return true
                }
                guard written else { return completion(FixtureError.closed) }
            }
            if isComplete { _ = Glibc.shutdown(fd, Int32(SHUT_WR)) }
            completion(nil)
        }
    }
}
final class LoopbackProxyListener {
    var onConnection: ((NWConnection) -> Void)?
    init(port: UInt16) {}
    func stop() {}
}
final class ConnectionStream: ByteStream, @unchecked Sendable {
    let c: NWConnection
    var onTerminated: (@Sendable (Error?) -> Void)?
    init(_ c: NWConnection, queue: DispatchQueue) { self.c = c }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        c.readSocket(maximumLength: maximumLength, completion: completion)
    }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        c.writeSocket(data, isComplete: isComplete, completion: completion)
    }
    func cancel() { c.cancel() }
}
