import Foundation
import NetworkExtension

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}
let settings = ProbeSettings.isolatedExample()
check(settings.ethernetAddress.lowercased() == "02:00:00:00:00:01", "Incorrect link address")
check(settings.tunnelRemoteAddress == "192.0.2.2", "Incorrect fixture peer")
check(settings.ipv4Settings?.addresses == ["192.0.2.1"], "Missing single fixture IPv4 address")
check(settings.ipv4Settings?.subnetMasks == ["255.255.255.255"], "Not an isolated host address")
let routes = settings.ipv4Settings?.includedRoutes ?? []
check(routes.count == 1 && routes[0].destinationAddress == "192.0.2.2" &&
      routes[0].destinationSubnetMask == "255.255.255.255", "Unexpected route scope")
check(settings.ipv6Settings == nil && settings.dnsSettings == nil && settings.proxySettings == nil, "Unexpected global settings")
// Invoke the entry points directly, never through NEVPNManager/OSSystemExtensionManager.
// The factory initializer is not a system-launched provider; this proves ONLY local denial.
let provider = TopspotEthernetProvider()
let contexts: [[String: NSObject]?] = [
    nil,
    [:],
    ["ready": NSNumber(value: true)],
    ["macLocalAdapterReady": NSNumber(value: true), "authenticatedSocketRelayReady": NSNumber(value: true)],
    ["supportedUseConfirmed": NSNumber(value: true), "isFixture": NSNumber(value: true)]
]
for options in contexts {
    var resultCount = 0
    provider.startTunnel(options: options) { error in
        let denial = error as NSError?
        check(denial?.domain == "org.topspot.ethernet.provider" && denial?.code == 1,
              "Expected an explicit startup denial")
        check(denial?.localizedDescription ==
              "Mac-local Ethernet-to-flow relay is not qualified for activation. No network settings were applied.",
              "Incorrect startup boundary")
        resultCount += 1
    }
    check(resultCount == 1, "Startup completion not delivered exactly once")
    var stopCount = 0
    provider.stopTunnel(with: .userInitiated) { stopCount += 1 }
    check(stopCount == 1, "Stop completion not delivered exactly once")
}
print("PASS: real settings object, one host route only, no DNS/proxy; \(contexts.count) startup denials and \(contexts.count) stop completions. No registration or activation.")
