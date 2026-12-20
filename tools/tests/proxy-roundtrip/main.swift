// Driver for a controlled loopback fixture only, not an app entry point.
// Replaces the authenticated radio transport with a dedicated loopback socket.
// The TCP client, LocalProxy, splice, mux at each end, SOCKS parser, and
// forwarding connection to the test origin are the production implementations.
import Darwin
import Foundation
import Network
import PassthroughCore

guard CommandLine.arguments.count == 4, let port = UInt16(CommandLine.arguments[1]),
      let mode = Mode(rawValue: CommandLine.arguments[2]), let origin = UInt16(CommandLine.arguments[3]),
      mode != .healthy || origin != 0 else { exit(2) }
enum Mode: String { case healthy, stalled, suspended, partial }
/// Guard the test harness itself: another process discovering its ephemeral
/// loopback port must not be able to use the test gateway as a general proxy.
/// Exact comparison only until the fixed test origin request; never generate
/// replies or alter bytes. The real SOCKS parser interprets the full request.
final class OriginOnlyStream: ByteStream, @unchecked Sendable {
    private let stream: ByteStream
    private let prefix: [UInt8]
    private let lock = NSLock()
    private var consumed = 0
    private var refused = false
    init(_ stream: ByteStream, port: UInt16) {
        self.stream = stream
        prefix = [5, 1, 0, 5, 1, 0, 1, 127, 0, 0, 1, UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]
    }
    var onTerminated: (@Sendable (Error?) -> Void)? {
        get { stream.onTerminated } set { stream.onTerminated = newValue }
    }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        stream.receive(maximumLength: maximumLength) { [self] data, end, error in
            let allowed = lock.withLock {
                guard !refused else { return false }
                if let data {
                    let n = min(data.count, prefix.count - consumed)
                    guard data.prefix(n).elementsEqual(prefix[consumed ..< consumed+n]) else {
                        refused = true; return false
                    }
                    consumed += n
                }
                return true
            }
            if allowed { completion(data, end, error) }
            else { stream.cancel(); completion(nil, true, MuxError.linkClosed) }
        }
    }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        stream.send(data, isComplete: isComplete, completion: completion)
    }
    func cancel() { stream.cancel() }
}

#if FIXTURE_BASELINE
let proxy = LocalProxy(port: port)
#else
// Fixture-local only. Each set contains at most the bounded number of test clients.
// Only the aggregate pass count crosses stdout; IDs and session material do not.
final class BoundaryTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var mac: [UInt64: UInt32] = [:]
    private var methods = Set<UInt64>(), admitted = Set<UInt32>()
    private var read = Set<UInt32>(), sent = Set<UInt32>()
    func local(_ event: LocalProxy.Phase) {
        lock.withLock {
            if let id = event.stream { mac[event.admission] = id }
            if event.stage == .methodBytesRead { _ = methods.insert(event.admission) }
        }
    }
    enum Boundary { case admitted, read, sent }
    func note(_ id: UInt32, _ phase: Boundary) {
        lock.withLock {
            switch phase {
            case .admitted: _ = admitted.insert(id)
            case .read: _ = read.insert(id)
            case .sent: _ = sent.insert(id)
            }
        }
    }
    var completed: Int { lock.withLock { methods.compactMap { mac[$0] }.filter {
        admitted.contains($0) && read.contains($0) && sent.contains($0)
    }.count } }
}
let trace = BoundaryTrace()
let proxy = LocalProxy(port: port, greetingTimeout: .milliseconds(500), observe: trace.local)

/// Transparent around the production gateway stream. Tracks the first nonempty
/// read and first >=2-byte successful write (or split writes); never inspects payloads.
final class ObservedPhoneStream: ByteStream, @unchecked Sendable {
    let stream: ByteStream, id: UInt32, trace: BoundaryTrace
    private let lock = NSLock()
    private var read = false, sent = 0
    init(_ stream: ByteStream, id: UInt32, trace: BoundaryTrace) {
        self.stream = stream; self.id = id; self.trace = trace
    }
    var onTerminated: (@Sendable (Error?) -> Void)? {
        get { stream.onTerminated } set { stream.onTerminated = newValue }
    }
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        stream.receive(maximumLength: maximumLength) { [self] data, end, error in
            if data?.isEmpty == false {
                let first = lock.withLock { let first = !read; read = true; return first }
                if first { trace.note(id, .read) }
            }
            completion(data, end, error)
        }
    }
    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        let count = data?.count ?? 0
        stream.send(data, isComplete: isComplete) { [self] error in
            if error == nil, count > 0 {
                let first = lock.withLock {
                    guard sent < 2 else { return false }
                    sent += count; return sent >= 2
                }
                if first { trace.note(id, .sent) }
            }
            completion(error)
        }
    }
    func cancel() { stream.cancel() }
}
DispatchQueue.global().async {
    while let command = readLine() {
        if command == "PHASES" { print("MATCHED \(trace.completed)"); fflush(stdout) }
    }
}
#endif
var config = SOCKS5Server.Configuration()
config.listens = false
config.logsDestinations = false
config.allowUDP = false
// A controlled test origin on loopback, never live cellular egress. This
// flag is fixture-only; production retains its private-destination policy.
config.refuseLocalDestinations = false
let socks = SOCKS5Server(configuration: config, authenticator: nil)
try socks.start()
let params = NWParameters.tcp
params.acceptLocalOnly = true
params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
let bridge = try NWListener(using: params)
let mq = DispatchQueue(label: "test.mac-mux"), pq = DispatchQueue(label: "test.phone-mux")
var phone: Mux?, mac: Mux?
var booted = false
func die(_ msg: String) -> Never { FileHandle.standardError.write(Data((msg + "\n").utf8)); exit(1) }
func activate() {
    guard !booted, let mac, let phone else { return }
    booted = true
    phone.onOpen = { port, stream in
        guard port == MuxSession.socksPort else { return stream.cancel() }
        switch mode {
        case .healthy:
            let guarded = OriginOnlyStream(stream, port: origin)
            #if FIXTURE_BASELINE
            socks.accept(guarded)
            #else
            stream.observeStreamID { id in
                trace.note(id, .admitted)
                socks.accept(ObservedPhoneStream(guarded, id: id, trace: trace))
            }
            #endif
        case .partial: stream.send(Data([5]), isComplete: false) { _ in }
        case .stalled, .suspended: break
        }
    }
    mac.onSuspend = { _ in
        if mode == .suspended { DispatchQueue.main.async { proxy.endpoint.start() } }
    }
    // Never announce this listener until our phone-side mux is installed.
    proxy.mux = mac
    phone.start()
    mac.start()
    if mode == .suspended { phone.close() } else { proxy.endpoint.start() }
}
proxy.endpoint.onAvailability = { state in
    switch state {
    case .ready:
        print("READY")
        fflush(stdout)
    case .portInUse, .unavailable: die("Fixture loopback listener failed to bind")
    default: break
    }
}
bridge.newConnectionHandler = { connection in
    phone = Mux(transport: ConnectionStream(connection, queue: pq), isOpener: false, queue: pq)
    // No additional client may attach to the fixture's mux transport.
    bridge.cancel()
    activate()
}
bridge.stateUpdateHandler = { state in
    switch state {
    case .ready:
        guard let port = bridge.port else { die("Missing loopback bridge port") }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        mac = Mux(transport: ConnectionStream(connection, queue: mq), isOpener: true,
                  queue: mq, resumable: true)
        activate()
    case .failed: die("Fixture mux transport unavailable")
    default: break
    }
}
bridge.start(queue: .main)
dispatchMain()
