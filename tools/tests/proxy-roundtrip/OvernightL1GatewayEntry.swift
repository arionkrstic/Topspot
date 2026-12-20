// Alternative test entry for the existing gateway fixture's helpers and real
// registration / SOCKS parser. Its fake egress consumes only two sentinel bytes.
let parser = SOCKS5Server()
phone.socks.perform = { parser.accept($0) }
let pair = wire(.usb)
phone.install(.usb, pair.1) { _ in require(false, "unexpected test handoff") }
let activeMux = Mux(transport: pair.0, isOpener: true, queue: macQueue,
                    sessionID: phone.mux!.sessionID, resumable: true)
activeMux.start()
let proxy = LocalProxy(port: 0, greetingTimeout: .seconds(3))
proxy.mux = activeMux
let clients = CommandLine.arguments.dropFirst(2).map { NWConnection(Int32($0)!) }
clients.forEach { proxy.endpoint.onConnection?($0) }
print("READY"); fflush(stdout)
DispatchQueue.global().async {
    while let command = readLine() {
        DispatchQueue.main.async {
            switch command {
            case "STOP": proxy.stop(); print("STOPPED"); fflush(stdout)
            case "STATE":
                let count = parser.prefixes.filter { $0 == Data([0xa9, 0x37]) }.count
                print("STATE \(count) \(parser.activeSessions) \(proxy.counters.openConnections) \(phone.socks.admissions)")
                fflush(stdout)
            default: break
            }
        }
    }
    exit(0)
}
dispatchMain()
