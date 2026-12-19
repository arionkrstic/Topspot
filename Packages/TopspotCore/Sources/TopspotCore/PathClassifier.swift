import Foundation

/// What actually carries a connection, judged from public path information after it
/// connects. `includePeerToPeer` only allows peer interfaces; it does not prove the
/// route used one, so every data link is classified before it is trusted to be what
/// the session agreed.
public enum ObservedPath: String, Equatable, Sendable {
    case peerToPeer          // awdl*, llw*
    case usb                 // anpi* (the network a cable brings up)
    case infrastructureWiFi  // en*, a shared access point
    case cellular            // pdp_ip*
    case personalHotspot     // bridge*/ap* or 172.20.10.0/28
    case loopback            // lo*
    case unknown
}

public enum PathClassifier {
    /// Interface name prefixes, checked in order.
    private static let prefixes: [(String, ObservedPath)] = [
        ("awdl", .peerToPeer), ("llw", .peerToPeer), ("anpi", .usb), ("bridge", .personalHotspot),
        ("ap", .personalHotspot), ("pdp_ip", .cellular), ("lo", .loopback), ("en", .infrastructureWiFi),
    ]

    private static func kind(of name: String) -> ObservedPath {
        prefixes.first { name.hasPrefix($0.0) }?.1 ?? .unknown
    }

    /// Network.framework lists available interfaces in preference order, not in-use
    /// order. Without an endpoint scope, accept a class only if every candidate agrees.
    public static func classify(interfaceNames: [String], addresses: [String] = []) -> ObservedPath {
        classify(interfaceNames: interfaceNames, addresses: addresses, scopedInterfaceNames: [])
    }

    /// Effective endpoint scopes can resolve a mixed list: the class must appear on the
    /// path and every nonempty scope must agree. A known hotspot address always wins.
    /// This identifies a route class, not a packet capture or physical AWDL proof.
    public static func classify(interfaceNames: [String], addresses: [String] = [],
                                scopedInterfaceNames: [String]) -> ObservedPath {
        if addresses.contains(where: isHotspotAddress) { return .personalHotspot }
        guard let first = interfaceNames.first else { return .unknown }
        let scopes = scopedInterfaceNames.filter { !$0.isEmpty }
        if let scope = scopes.first {
            let scoped = kind(of: scope)
            guard scoped != .unknown,
                  scopes.allSatisfy({ kind(of: $0) == scoped }),
                  interfaceNames.contains(where: { kind(of: $0) == scoped }) else { return .unknown }
            return scoped
        }
        let candidate = kind(of: first)
        return interfaceNames.dropFirst().allSatisfy { kind(of: $0) == candidate } ? candidate : .unknown
    }

    /// Whether an interface must never carry the peer Wi-Fi link: everything that is not
    /// recognisably peer-to-peer, including infrastructure Wi-Fi and Ethernet (`en*`),
    /// tunnels (`utun*`, `ipsec*`), cellular, Personal Hotspot, the cable's network,
    /// loopback and unknown names. The Network.framework adapter prohibits these
    /// interfaces by instance; the path check after connect remains the final gate.
    public static func excludedFromPeerLink(interfaceName: String) -> Bool {
        kind(of: interfaceName) != .peerToPeer
    }

    /// Personal Hotspot always uses 172.20.10.0/28.
    public static func isHotspotAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 172 && parts[1] == 20 && parts[2] == 10 && parts[3] < 16
    }

    /// Whether an observed path may carry data for the agreed transport. Personal
    /// Hotspot and shared Wi-Fi never count as peer-to-peer; nothing counts as USB but
    /// the cable's own network or usbmuxd's loopback delivery. BLE data does not use IP paths.
    public static func accepts(_ path: ObservedPath, for transport: TransportKind) -> Bool {
        switch transport {
        case .peerWiFi: return path == .peerToPeer
        // usbmuxd delivers the cable's connection to the iPhone over loopback; the
        // bound handshake, not the path, proves it is the paired Mac.
        case .usb: return path == .usb || path == .loopback
        case .bluetooth: return false
        }
    }
}
