// Fixture only. No app installation, physical phone, configd, routes or DNS changes.
// The old server only provides its parser after start(); keep both listeners loopback
// only, protected by the one-use credential received on the parent-owned stdin pipe.
import Foundation
import Network
@testable import PassthroughCore

guard CommandLine.arguments.count == 2, let port = UInt16(CommandLine.arguments[1]), port >= 1024,
      let token = readLine(), token.utf8.count == 64 else { exit(2) }
var config = SOCKS5Server.Configuration()
config.port = port
config.loopbackOnly = true
config.refuseLocalDestinations = false // owned high-port loopback fixture only
#if !ORIGINAL
config.logsDestinations = false
config.localDNSFallback = .deviceResolverOnly
// Check the actual production socket parameters without opening a radio or touching settings.
var phone = SOCKS5Server.Configuration()
phone.strictCellular = true; phone.listens = false; phone.logsDestinations = false
let egress = SOCKS5Server(configuration: phone, authenticator: nil)
for tcp in [true, false] {
    let p = egress.remoteParameters(tcp: tcp, diagnosticInterface: { fatalError("strict mode consulted an override") })
    precondition(p.requiredInterfaceType == .cellular && p.requiredInterface == nil)
}
precondition(DNSRedirect.deviceServer(from: []) == nil)
precondition(DNSRedirect.deviceServer(from: ["127.0.0.1", "::1", "::"]) == nil)
precondition(DNSRedirect.deviceServer(from: ["127.0.0.1", "192.0.2.53"]) == "192.0.2.53")
#endif
let server = SOCKS5Server(configuration: config) { $0 == "fixture" && $1 == token }
try server.start()
print("READY"); fflush(stdout)
_ = readLine()
server.stop()
