import Foundation
import NetworkExtension

/// Compile-only Ethernet provider, isolated from shipping targets. In the proposed topology
/// the Mac would terminate link-layer traffic and the phone would receive only authenticated
/// socket flows. Neither this SDK probe nor a ready flag establishes a qualified Mac-side
/// flow adapter or that this topology is within Apple's supported Ethernet tunnel use.
@objc(TopspotEthernetProvider)
final class TopspotEthernetProvider: NEEthernetTunnelProvider {
    static let unavailable = NSError(domain: "org.topspot.ethernet.provider", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Mac-local Ethernet-to-flow relay is not qualified for activation. No network settings were applied."])
    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        completionHandler(Self.unavailable)
    }
    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // Start cannot acquire settings or open a session, so this instance owns none.
        completionHandler()
    }
}
