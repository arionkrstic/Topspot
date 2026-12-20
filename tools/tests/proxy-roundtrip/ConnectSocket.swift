// Linux-only transport seam. This is not Network.framework: no path monitor,
// radio, TLS, DNS, UDP, interface choice, or simulated waiting path exists.
import Foundation
import Glibc

public struct IPv4Address: Hashable, Sendable {
    let rawValue: Data
    init?(_ raw: Data) { guard raw.count == 4 else { return nil }; rawValue = raw }
}
public struct IPv6Address: Hashable, Sendable {
    let rawValue: Data
    init?(_ raw: Data) { guard raw.count == 16 else { return nil }; rawValue = raw }
    init?(_ text: String) {
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        rawValue = withUnsafeBytes(of: address) { Data($0) }
    }
}
public enum NWEndpoint {
    public enum Host: Hashable, Sendable { case ipv4(IPv4Address), ipv6(IPv6Address), name(String, String?) }
    public struct Port: RawRepresentable, Hashable, Sendable { public let rawValue: UInt16; public init?(rawValue: UInt16) { self.rawValue = rawValue } }
    case hostPort(host: Host, port: Port)
}
enum NWError: Error { case posix(POSIXErrorCode), dns(Int32) }

final class FixtureOrigin: @unchecked Sendable {
    let port: UInt16
    private let lock = NSLock()
    private var started = 0
    var dialCount: Int { lock.withLock { started } }
    // Existence/ownership comes from a bound descriptor inherited from the
    // driver, not from an untrusted port number or request field.
    init(socket fd: Int32) {
        precondition(fd > 2)
        var type: Int32 = 0
        var typeSize = socklen_t(MemoryLayout<Int32>.size)
        precondition(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &typeSize) == 0 && type == SOCK_STREAM.rawValue)
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        precondition(status == 0 && size == MemoryLayout<sockaddr_in>.size && address.sin_family == AF_INET
            && address.sin_addr.s_addr == inet_addr("127.0.0.1") && address.sin_port != 0)
        port = UInt16(bigEndian: address.sin_port)
    }

    func dial(_ endpoint: NWEndpoint) -> Result<Int32, NWError> {
        // Reject everything except this test's one numerically specified owned
        // endpoint BEFORE making a socket. No address below originates in a request.
        guard case .hostPort(.ipv4(let host), let requestedPort) = endpoint,
              host.rawValue.elementsEqual([127, 0, 0, 1]), requestedPort.rawValue == port else {
            return .failure(.posix(.ENETUNREACH))
        }
        lock.withLock { started += 1 }
        let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), Int32(IPPROTO_TCP))
        guard fd >= 0 else { return .failure(.posix(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let saved = errno
            _ = Glibc.close(fd)
            return .failure(.posix(POSIXErrorCode(rawValue: saved) ?? .EIO))
        }
        return .success(fd)
    }
}

final class NWConnection: FixtureSocket, @unchecked Sendable {
    enum State { case ready, waiting(NWError), failed(NWError), cancelled }
    enum ContentContext { case finalMessage }
    enum SendCompletion { case idempotent, contentProcessed((NWError?) -> Void) }
    struct Path { let remoteEndpoint: NWEndpoint? }
    var stateUpdateHandler: ((State) -> Void)?
    private let error: NWError?
    private let originEndpoint: NWEndpoint?
    private var callbacks: DispatchQueue?
    var currentPath: Path? { error == nil ? Path(remoteEndpoint: originEndpoint) : nil }

    override init(_ fd: Int32) {
        error = nil; originEndpoint = nil
        super.init(fd)
    }
    init(to endpoint: NWEndpoint, using origin: FixtureOrigin) {
        originEndpoint = endpoint
        switch origin.dial(endpoint) {
        case .success(let fd): error = nil; super.init(fd)
        case .failure(let failure): error = failure; super.init(-1)
        }
    }
    func start(queue: DispatchQueue) {
        callbacks = queue
        queue.async { [self] in
            guard cancelCount == 0 else { return }
            stateUpdateHandler?(error.map(State.failed) ?? .ready)
        }
    }
    override func cancel() {
        super.cancel()
        callbacks?.async { [self] in
            let terminal = stateUpdateHandler
            stateUpdateHandler = nil
            terminal?(.cancelled)
        }
    }
    func receive(minimumIncompleteLength: Int, maximumLength: Int,
                 completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        precondition(minimumIncompleteLength == 1)
        readSocket(maximumLength: maximumLength) { [queue = callbacks!] data, end, error in
            queue.async { completion(data, nil, end, error.map { _ in .posix(.EIO) }) }
        }
    }
    func send(content: Data?, contentContext: ContentContext? = nil, isComplete: Bool = false,
              completion: SendCompletion) {
        writeSocket(content, isComplete: isComplete) { [queue = callbacks!] error in
            if case .contentProcessed(let callback) = completion {
                queue.async { callback(error.map { _ in .posix(.EIO) }) }
            }
        }
    }
}
