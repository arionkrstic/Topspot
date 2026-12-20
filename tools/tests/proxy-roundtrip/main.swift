// Driver for a controlled loopback fixture only, not an app entry point.
// Replaces the authenticated radio transport with a dedicated loopback socket.
// The TCP client, LocalProxy, splice, mux at each end, SOCKS parser, and
// forwarding connection to the test origin are the production implementations.
import Darwin
import Foundation
import Network
import PassthroughCore

guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[1]),
      let mode = Mode(rawValue: CommandLine.arguments[2]) else { exit(2) }
enum Mode: String { case healthy, stalled, suspended, partial }
#if FIXTURE_BASELINE
let proxy = LocalProxy(port: port)
#else
let proxy = LocalProxy(port: port, greetingTimeout: .milliseconds(500))
#endif
var config = SOCKS5Server.Configuration()
config.listens = false
config.logsDestinations = false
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
        case .healthy: socks.accept(stream)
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
