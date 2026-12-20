import Foundation
import NetworkExtension

/// These addresses are documentation-only fixtures, never real endpoint defaults.
/// This object can be examined offline without setting routes or starting NetworkExtension.
enum ProbeSettings {
    static func isolatedExample() -> NEEthernetTunnelNetworkSettings {
        let result = NEEthernetTunnelNetworkSettings(
            tunnelRemoteAddress: "192.0.2.2", ethernetAddress: "02:00:00:00:00:01", mtu: 1380)
        let v4 = NEIPv4Settings(addresses: ["192.0.2.1"], subnetMasks: ["255.255.255.255"])
        v4.includedRoutes = [NEIPv4Route(destinationAddress: "192.0.2.2", subnetMask: "255.255.255.255")]
        result.ipv4Settings = v4
        return result
    }
}
