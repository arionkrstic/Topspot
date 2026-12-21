// Modified for Topspot (2026-12-19): adds `deviceServer(from:)` (the phone's
// own resolver or nothing, never `fallback`) and `refusal(for:)` (a DNS
// REFUSED answer to a query that has nowhere to go), used by
// `SOCKS5Server.Configuration.localDNSFallback`. `server(from:)` and the
// rest are unchanged.
// Modified for Topspot (2026-12-21): `refusal(for:)` shares `CellularDNS`'s
// strict single-question and EDNS(0) bounds checks; output format is unchanged.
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
        guard let parsed = CellularDNS.parseQuestionForRefusal(query) else { return nil }
        var answer = parsed.id
        answer.append(0x80 | (parsed.rd ? 0x01 : 0x00))   // QR, opcode 0, RD kept
        answer.append(0x05)                               // REFUSED
        answer += [0, 1, 0, 0, 0, 0, 0, 0]                // one question, nothing else
        answer += parsed.rawQuestion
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
