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
    /// - Parameters:
    ///   - interfaceNames: names from the path, first is the one in use.
    ///   - addresses: local and remote IPv4 addresses as dotted strings, if known.
    public static func classify(interfaceNames: [String], addresses: [String] = []) -> ObservedPath {
        if addresses.contains(where: isHotspotAddress) { return .personalHotspot }
        guard let name = interfaceNames.first else { return .unknown }
        if name.hasPrefix("awdl") || name.hasPrefix("llw") { return .peerToPeer }
        if name.hasPrefix("anpi") { return .usb }
        if name.hasPrefix("bridge") || name.hasPrefix("ap") { return .personalHotspot }
        if name.hasPrefix("pdp_ip") { return .cellular }
        if name.hasPrefix("lo") { return .loopback }
        if name.hasPrefix("en") { return .infrastructureWiFi }
        return .unknown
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
