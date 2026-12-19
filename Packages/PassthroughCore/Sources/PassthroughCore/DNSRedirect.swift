// Modified for Topspot (2026-12-19): adds `deviceServer(from:)` (the phone's
// own resolver or nothing, never `fallback`) and `refusal(for:)` (a DNS
// REFUSED answer to a query that has nowhere to go), used by
// `SOCKS5Server.Configuration.localDNSFallback`. `server(from:)` and the
// rest are unchanged.
import Foundation
import Network
import CResolv

/// DNS the Mac aims at a private address (typically its Wi-Fi router, which
/// Tailscale or DHCP left as the resolver) can never be answered through the
/// phone. Instead of refusing it, the phone forwards the query unchanged to
/// the DNS server of its own network (the carrier's, or its Wi-Fi's), falling
/// back to `fallback` when it knows none. Replies go back under the address
/// the Mac asked, so nothing on the Mac notices. Mirrors DnsRedirect.kt.
public enum DNSRedirect {
    public static let port: UInt16 = 53
    public static let fallback = "1.1.1.1"

    /// A DNS query to a private/local IP address, which would otherwise be refused.
    public static func applies(to address: SOCKS5.Address) -> Bool {
        guard address.port.rawValue == port, address.isLocalOnly else { return false }
        switch address.host {
        case .ipv4, .ipv6: return true
        default: return false
        }
    }

    /// The server to use: the first real one the phone's network provides, else `fallback`.
    public static func server(from system: [String]) -> String {
        deviceServer(from: system) ?? fallback
    }

    /// Topspot: the first real server the phone's network provides, or nil
    /// when it provides none. Never `fallback`.
    public static func deviceServer(from system: [String]) -> String? {
        system.first { candidate in
            let bare = candidate.split(separator: "%").first.map(String.init) ?? candidate
            if let v4 = IPv4Address(bare) { return !v4.isLoopback && v4 != .any }
            if let v6 = IPv6Address(bare) { return !v6.isLoopback && v6 != .any }
            return false
        }
    }

    /// Topspot: a REFUSED (RCODE 5) answer to `query`, so the asker fails at
    /// once instead of waiting out its timeout; nil unless `query` is a
    /// standard DNS question (opcode 0, one question, no answers). The answer
    /// keeps the ID, the RD bit and the question, and drops any additional
    /// records (EDNS).
    public static func refusal(for query: Data) -> Data? {
        let b = [UInt8](query)
        guard b.count >= 12 else { return nil }
        func word(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        guard b[2] & 0x80 == 0, b[2] & 0x78 == 0, word(4) == 1, word(6) == 0, word(8) == 0 else { return nil }
        // The question: labels up to the root, then QTYPE and QCLASS.
        var i = 12
        while true {
            guard i < b.count else { return nil }
            let length = Int(b[i])
            if length == 0 { i += 1; break }
            guard length & 0xC0 == 0 else { return nil }   // no compression in a question
            i += 1 + length
        }
        guard i + 4 <= b.count else { return nil }
        var answer = Array(b[0..<2])
        answer.append(0x80 | (b[2] & 0x01))   // QR, opcode 0, RD kept
        answer.append(0x05)                   // REFUSED
        answer += [0, 1, 0, 0, 0, 0, 0, 0]    // one question, nothing else
        answer += b[12..<(i + 4)]
        return Data(answer)
    }

    /// The DNS servers the phone's resolver uses right now, in order.
    public static func systemServers() -> [String] {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard pt_system_dns_servers(&buffer, Int32(buffer.count)) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map(String.init)
    }

    /// Where to send a redirected query from this phone, right now.
    static func target() -> NWEndpoint {
        .hostPort(host: NWEndpoint.Host(server(from: systemServers())), port: NWEndpoint.Port(rawValue: port)!)
    }
}
