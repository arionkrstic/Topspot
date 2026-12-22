// Native routing policy: inspect only. Never modifies or labels a foreign route as owned.
// CIDR and RouteEntry are reused directly from Passthrough's HelperLogic/Routes.swift.
import Foundation

enum CoexistenceIssue: String, Error, LocalizedError {
    case inventory = "Could not read the current routes or DNS configuration."
    case fullTunnel = "Another tunnel already routes Internet traffic. Check its exit-node or full-tunnel setting."
    case overlap = "Another network already uses a Topspot tunnel address or split route."
    case privateDNS = "Topspot cannot preserve the route to an existing private or scoped DNS resolver."
    case changed = "Another network's routes or split DNS changed; reconnect to re-evaluate them."
    case activation = "Topspot's routed interface or selected DNS resolver is not active yet."
    case dnsResponse = "The phone relay DNS check failed."
    case ipv6DNSResponse = "The optional IPv6 phone relay DNS check failed."
    case vpnDNSResponse = "VPN DNS could not resolve the test query. Check the VPN’s upstream DNS and retry."
    var errorDescription: String? { rawValue }
}

struct CoexistenceNetwork {
    enum Kind { case ordinary, loopback, pointToPoint }
    struct Route: Hashable {
        var prefix: CIDR
        var gateway: String
        var iface: String
        var scoped: Bool
        var unusable: Bool
        var ephemeral: Bool

        var isLocalHousekeepingLink: Bool {
            guard prefix == CIDR("224.0.0.0/4") || prefix == CIDR("255.255.255.255/32"),
                  gateway.hasPrefix("link#"), let index = UInt32(gateway.dropFirst(5)) else { return false }
            return index > 0 && gateway == "link#\(index)" && !unusable && !ephemeral
        }
    }
    struct Resolver: Hashable {
        var domain = ""
        var servers = [String]()
        var iface: String?
        var mdns = false
        var scope: Scope = .global
        var port = 53
        var search: [String] = []
        enum Scope: String { case global, scoped, service }
    }
    var interfaces: [String: Kind]
    var routes: [Route]
    var resolvers: [Resolver]
    struct Packets {
        let index, sent, received: UInt32
    }
    var packets: [String: Packets] = [:]
    var ordinaryAddresses: AddressEvidence?
    struct AddressEvidence {
        private(set) var v4 = false, v6 = false
        var label: String { v4 ? (v6 ? "dual" : "v4") : (v6 ? "v6" : "none") }
        // Retain family flags only, not host addresses. This is deliberately
        // independent of default route election; not a reachability verdict.
        mutating func observe(_ bytes: [UInt8]) {
            switch bytes.count {
            case 4:
                guard bytes[0] != 0, bytes[0] != 127, bytes[0] < 224,
                      !bytes.starts(with: [169, 254]) else { return }
                v4 = true
            case 16:
                let global = bytes[0] & 0xe0 == 0x20
                let local = bytes[0] & 0xfe == 0xfc && !bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
                if global || local { v6 = true }
            default: break
            }
        }
    }
    // Only the first unscoped resolver without a supplemental domain wins.
    var primary: Resolver? {
        resolvers.first { $0.scope == .global && $0.domain.isEmpty && !$0.mdns }
    }

    // Without a scoped socket, an ifscope-only route is not evidence of reachability.
    // A tie on different paths is ambiguous, not permission to take the first row.
    func bestRoutes(to address: String, scopedTo iface: String? = nil) -> [Route] {
        let matching = routes.filter {
            guard iface == nil ? !$0.scoped : $0.iface == iface else { return false }
            return $0.prefix.contains(address)
        }
        guard let length = matching.map({ $0.prefix.prefixLength }).max() else { return [] }
        return matching.filter { $0.prefix.prefixLength == length }
    }

    func splitDNSHasIndependentPath(_ rule: Resolver, excluding own: String?) -> Bool {
        if rule.mdns { return true } // Bonjour stays on the multicast stack, not an ordinary DNS server.
        guard !rule.servers.isEmpty else { return false }
        return rule.servers.allSatisfy { address in
            let path = bestRoutes(to: address, scopedTo: rule.iface)
            guard let first = path.first, first.iface != own, !first.unusable,
                  path.allSatisfy({ !$0.unusable && $0.iface == first.iface }),
                  first.prefix.prefixLength > 1 || rule.iface != nil else { return false }
            return interfaces[first.iface] != nil
        }
    }
}

// Passive observations only. A tunnel can answer DNS locally even with a dead
// peer path. Neither aggregate traffic nor silence is a reason to end the lease.
struct VPNPathObservation {
    typealias Network = CoexistenceNetwork
    private let vpn: String?
    private let ordinary4: Set<String>
    private var previous: Network.Packets?
    private var next: ContinuousClock.Instant
    private var remaining = 11 // at most once per 30 seconds, no catch-up bursts

    init(_ plan: NativeRouteCoexistence, now: ContinuousClock.Instant) {
        let baseline = plan.baseline
        let candidates = plan.dnsTunnels.isEmpty ? Set(baseline.routes.filter {
            !$0.scoped && !$0.unusable && !$0.ephemeral && !$0.isLocalHousekeepingLink &&
            $0.prefix.prefixLength > 1 && baseline.interfaces[$0.iface] == .pointToPoint
        }.map(\.iface)) : plan.dnsTunnels
        // Don't combine unrelated tunnels' traffic, or guess which provider owns one.
        vpn = candidates.count == 1 ? candidates.first : nil
        ordinary4 = Set(baseline.routes.filter {
            !$0.scoped && !$0.unusable && !$0.prefix.isIPv6 && $0.prefix.prefixLength == 0 &&
            baseline.interfaces[$0.iface] == .ordinary
        }.map(\.iface))
        next = now
    }

    mutating func sample(_ network: Network, own: String, now: ContinuousClock.Instant,
                         primary: (Bool) -> String?) -> String? {
        guard let vpn, remaining > 0, now >= next else { return nil }
        remaining -= 1
        next = now.advanced(by: .seconds(30))
        let current = network.packets[vpn]
        let traffic: String
        if let old = previous, let current, old.index == current.index,
           current.sent >= old.sent, current.received >= old.received {
            switch (current.sent > old.sent, current.received > old.received) {
            case (true, true): traffic = "both"
            case (true, false): traffic = "out-only"
            case (false, true): traffic = "in-only"
            case (false, false): traffic = "idle"
            }
        } else { traffic = "unknown" }
        previous = current
        func role(_ iface: String?) -> String {
            guard let iface else { return "unknown" }
            if iface == own { return "relay" }
            if iface == vpn { return "vpn" }
            return ordinary4.contains(iface) ? "original-v4" : "other"
        }
        let retained = network.routes.filter {
            ordinary4.contains($0.iface) && !$0.unusable && !$0.prefix.isIPv6 && $0.prefix.prefixLength == 0
        }
        let underlay = ordinary4.isEmpty ? "none-before" : retained.isEmpty ? "missing" :
            retained.allSatisfy(\.scoped) ? "scoped-only" : "unscoped"
        return "vpn-packets=\(traffic) original-default4=\(underlay) primary4=\(role(primary(false))) primary6=\(role(primary(true))) dns-binding=\(role(network.primary?.iface)) ordinary-addresses=\(network.ordinaryAddresses?.label ?? "unknown")"
    }
}

struct NativeRouteCoexistence {
    typealias Network = CoexistenceNetwork
    static let virtualDNS = "10.7.0.1"
    // Test the tunnel-only monitor hypothesis without relying on a name. Match
    // the overlay prefix, protected resolver and stable interface index.
    static let vpnLinkAddress = VPNLinkIdentity.address
    func needsVPNLink(in network: Network, excluding own: String?) -> Bool {
        guard let overlay = Self.overlayForLink(in: network, excluding: own) else { return false }
        guard baseline.routes.contains(overlay), dnsTunnels.contains(overlay.iface) else { return false }
        guard let original = baseline.packets[overlay.iface], original.index > 0 else { return false }
        return network.packets[overlay.iface]?.index == original.index
    }
    static func overlayForLink(in network: Network, excluding own: String?) -> Network.Route? {
        let marker = Self.vpnLinkAddress
        guard let evidence = network.ordinaryAddresses, !evidence.v4, !evidence.v6,
              !network.routes.contains(where: { row in
            if row.iface == own { return false }
            if row.prefix.prefixLength > 1 && row.prefix.contains(marker) { return true }
            return !row.scoped && !row.unusable && row.prefix.prefixLength == 0 &&
                network.interfaces[row.iface] == .ordinary
        }), !network.resolvers.contains(where: { $0.servers.contains(marker) }),
        let overlay = network.routes.first(where: { row in
            row.prefix == CIDR("100.64.0.0/10") && !row.scoped && !row.unusable && !row.ephemeral &&
                row.iface != own && network.interfaces[row.iface] == .pointToPoint
        }) else { return nil }
        let matches = network.resolvers.filter { $0.servers.contains("100.100.100.100") }
        guard matches.contains(where: { $0.scope == .global }), matches.allSatisfy({
            !$0.mdns && $0.port == 53 && ($0.iface == nil || $0.iface == overlay.iface)
        }) else { return nil }
        let paths = network.bestRoutes(to: "100.100.100.100")
        guard !paths.isEmpty, paths.allSatisfy({ $0.iface == overlay.iface && !$0.unusable }) else { return nil }
        return overlay
    }
    static let cloudflareIPv6DNS = "2606:4700:4700::1111"
    static let reserved = [virtualDNS, "10.7.0.2", "fd00:7::1", "fd00:7::2"]
    static let halves = ["0.0.0.0/1","128.0.0.0/1","::/1","8000::/1"].compactMap(CIDR.init)
    let baseline: Network
    let dnsServers: [String]
    let dnsSearchDomains: [String]
    let supplementalDNS: [String: [String]]
    let primaryRank = "First"
    private struct DNSPath: Hashable {
        let server: String
        let scope: String?
        let iface: String
    }
    private let protectedDNSPaths: Set<DNSPath>
    fileprivate var dnsTunnels: Set<String> {
        Set(protectedDNSPaths.map(\.iface).filter { baseline.interfaces[$0] == .pointToPoint })
    }
    let preservingVPNDefaultDNS: Bool
    let usesCloudflareIPv6DNS: Bool

    var dnsFailure: CoexistenceIssue {
        if preservingVPNDefaultDNS { return .vpnDNSResponse }
        return usesCloudflareIPv6DNS ? .ipv6DNSResponse : .dnsResponse
    }

    init(_ snapshot: Network, useCloudflareIPv6: Bool = false) throws {
        try Self.checkRoutes(snapshot, excluding: nil)
        baseline = snapshot
        let primary = snapshot.primary
        if let primary, !primary.servers.isEmpty {
            // A VPN may intentionally own the entire DNS namespace without owning Internet routes.
            // Do not send those names to a phone resolver or convert a scoped setting to a global one.
            guard primary.port == 53 else { throw CoexistenceIssue.privateDNS }
            let tunnelPaths = primary.servers.map { server in
                snapshot.bestRoutes(to: server, scopedTo: primary.iface).contains { snapshot.interfaces[$0.iface] == .pointToPoint }
            }
            let unboundUsesTunnel = primary.servers.contains { server in
                snapshot.bestRoutes(to: server).contains { snapshot.interfaces[$0.iface] == .pointToPoint }
            }
            if unboundUsesTunnel || tunnelPaths.contains(true) || primary.iface.map({ snapshot.interfaces[$0] == .pointToPoint }) == true {
                guard !tunnelPaths.contains(false), primary.port == 53, snapshot.splitDNSHasIndependentPath(primary, excluding: nil),
                      // We publish unscoped; it must also work without binding to the original interface.
                      primary.servers.allSatisfy({ address in
                          let paths = snapshot.bestRoutes(to: address)
                          return !paths.isEmpty && paths.allSatisfy {
                              !$0.unusable && $0.prefix.prefixLength > 1 && snapshot.interfaces[$0.iface] == .pointToPoint &&
                              (primary.iface == nil || primary.iface == $0.iface)
                          }
                      }) else { throw CoexistenceIssue.privateDNS }
                dnsServers = primary.servers
                preservingVPNDefaultDNS = true
                usesCloudflareIPv6DNS = false
            } else {
                // Don't silently replace an unscoped localhost filtering resolver either.
                if primary.servers.contains(where: { server in
                    snapshot.bestRoutes(to: server).contains { snapshot.interfaces[$0.iface] == .loopback }
                }) { throw CoexistenceIssue.privateDNS }
                dnsServers = [useCloudflareIPv6 ? Self.cloudflareIPv6DNS : Self.virtualDNS]
                preservingVPNDefaultDNS = false
                usesCloudflareIPv6DNS = useCloudflareIPv6
            }
        } else {
            // No infrastructure Wi-Fi / no ordinary DNS is a valid starting state.
            dnsServers = [useCloudflareIPv6 ? Self.cloudflareIPv6DNS : Self.virtualDNS]
            preservingVPNDefaultDNS = false
            usesCloudflareIPv6DNS = useCloudflareIPv6
        }
        if usesCloudflareIPv6DNS {
            try Self.checkSelectedDNSRoutes(snapshot, excluding: nil, servers: dnsServers)
        }
        // A first-ranked service can take the search list from the prior service.
        // Keep single-label lookups working without forwarding private suffixes to the phone.
        dnsSearchDomains = primary?.search ?? []
        guard dnsSearchDomains.count <= 32,
              dnsSearchDomains.allSatisfy(Self.validDomain) else { throw CoexistenceIssue.privateDNS }
        var fallback: [String: [String]] = [:]
        if let primary, !preservingVPNDefaultDNS {
            for suffix in dnsSearchDomains where !Self.splitRules(snapshot).contains(where: { rule in
                rule.scope == .global && !rule.domain.isEmpty && (suffix == rule.domain || suffix.hasSuffix("." + rule.domain))
            }) {
                var ordinary = primary; ordinary.iface = nil
                guard primary.port == 53,
                      snapshot.splitDNSHasIndependentPath(ordinary, excluding: nil) else { throw CoexistenceIssue.privateDNS }
                fallback[suffix] = primary.servers
            }
        }
        supplementalDNS = fallback
        var paths = Set<DNSPath>()
        func protect(_ rule: Network.Resolver) throws {
            guard !rule.mdns else { return }
            guard snapshot.splitDNSHasIndependentPath(rule, excluding: nil) else { throw CoexistenceIssue.privateDNS }
            for server in rule.servers {
                guard let route = snapshot.bestRoutes(to: server, scopedTo: rule.iface).first else {
                    throw CoexistenceIssue.privateDNS
                }
                paths.insert(.init(server: server, scope: rule.iface, iface: route.iface))
            }
        }
        for rule in Self.splitRules(snapshot) { try protect(rule) }
        // The helper's default VPN probe and the search-domain copies are unbound.
        if preservingVPNDefaultDNS { try protect(.init(servers: dnsServers)) }
        for servers in fallback.values { try protect(.init(servers: servers)) }
        protectedDNSPaths = paths
    }

    static func validDomain(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 253 else { return false }
        return s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }
    }

    private static func splitRules(_ network: Network) -> Set<Network.Resolver> {
        // Includes service-specific/scoped-only supplemental domains; unscoped global
        // search order isn't treated as an interface identifier.
        Set(network.resolvers.filter { !$0.domain.isEmpty || $0.scope == .service })
    }

    // Prefix unions, not just "/1" strings: a VPN may elect either family using four,
    // eight, or more slices. One large advertised subnet is not itself an exit node.
    static func covers(_ target: CIDR, with ranges: [CIDR]) -> Bool {
        func last(_ net: CIDR) -> [UInt8] {
            net.bytes.enumerated().map { i, byte in
                let used = min(8, max(0, net.prefixLength - i * 8))
                return byte | UInt8(255 >> used)
            }
        }
        let upper = last(target)
        var next = target.bytes
        let ordered = ranges.filter { $0.isIPv6 == target.isIPv6 && ($0.contains(target) || target.contains($0)) }
            .sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        for net in ordered {
            let hi = last(net)
            if hi.lexicographicallyPrecedes(next) { continue }
            if next.lexicographicallyPrecedes(net.bytes) { return false }
            if !hi.lexicographicallyPrecedes(upper) { return true }
            next = hi
            for i in next.indices.reversed() { next[i] &+= 1; if next[i] != 0 { break } }
        }
        return false
    }

    private static func checkRoutes(_ network: Network, excluding own: String?) throws {
        let tunnels = network.routes.filter { $0.iface != own && !$0.scoped && !$0.unusable && network.interfaces[$0.iface] == .pointToPoint }
        let ranges = tunnels.map(\.prefix)
        if !ranges.isEmpty && (covers(CIDR("0.0.0.0/0")!, with: ranges + CIDR.nonPublic) ||
                              covers(CIDR("2000::/3")!, with: ranges)) { throw CoexistenceIssue.fullTunnel }
        for route in network.routes where route.iface != own {
            guard let kind = network.interfaces[route.iface] else { throw CoexistenceIssue.inventory }
            if !route.scoped && route.prefix.prefixLength == 1 { throw CoexistenceIssue.overlap }
            // XNU can add a local host route for the newly assigned interface address
            // on loopback. These two hosts were verified unclaimed before creation;
            // never exempt the peer/DNS address, or an encompassing existing network.
            if own != nil && kind == .loopback && ["10.7.0.2", "fd00:7::2"].contains(route.prefix.address)
                && route.prefix.prefixLength == (route.prefix.isIPv6 ? 128 : 32) { continue }
            if route.prefix.prefixLength > 1 && Self.reserved.contains(where: route.prefix.contains) { throw CoexistenceIssue.overlap }
        }
    }

    static func waitForInitialElection(until deadline: ContinuousClock.Instant, now: () -> ContinuousClock.Instant,
                                       pause: (TimeInterval) -> Void, verify: () throws -> Void) throws {
        var last = CoexistenceIssue.activation
        while now() < deadline {
            do { try verify(); return }
            catch let issue as CoexistenceIssue where issue == .activation || issue == .changed {
                // Only during initial configd election, never during heartbeat checks.
                // Never accept a changed baseline; require the entire policy to pass.
                last = issue
                let remaining = now().duration(to: deadline).components
                let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) * 1e-18
                guard seconds > 0 else { break }
                pause(min(0.12, seconds))
            }
        }
        throw last
    }

    private static func checkSelectedDNSRoutes(_ network: Network, excluding own: String?, servers: [String]) throws {
        // An opted-in public relay resolver must not already have a more-specific
        // non-relay path that outranks our /1 route and misroutes DNS queries.
        for route in network.routes where route.iface != own {
            guard network.interfaces[route.iface] != nil else { throw CoexistenceIssue.inventory }
            if !route.scoped && route.prefix.prefixLength > 1 && servers.contains(where: route.prefix.contains) {
                throw CoexistenceIssue.overlap
            }
        }
    }

    func verifyResolverResponse(interface: String,
                                validate: (String) throws -> Void,
                                probe: (String, UInt16, ContinuousClock.Instant) -> Bool) throws {
        // Re-check that the kernel would send the DNS query over the selected route,
        // not over ordinary Wi-Fi. A successful reply alone would not establish this.
        try validate(interface)
        // Bound total activation time; never use a public fallback when scoped DNS failed.
        // A VPN forwarder can return SERVFAIL while its upstream path is being rebuilt.
        // Keep the ordinary relay budget unchanged and share one cap across VPN servers.
        let deadline = ContinuousClock.now.advanced(by: .seconds(preservingVPNDefaultDNS ? 6 : 3))
        let servers = dnsServers.prefix(3)
        for (index, server) in servers.enumerated() {
            let now = ContinuousClock.now
            guard now < deadline else { break }
            let until = now.advanced(by: now.duration(to: deadline) / (servers.count - index))
            if probe(server, 53, until) {
                try validate(interface)
                return
            }
        }
        throw dnsFailure
    }

    func validateAfterActivation(_ current: Network, interface name: String) throws {
        try validateAfterActivation(current, interface: name, report: { _ in })
    }
    func validateAfterActivation(_ current: Network, interface name: String, report: (String) -> Void) throws {
        guard current.interfaces[name] == .pointToPoint else { throw CoexistenceIssue.activation }
        try Self.checkRoutes(current, excluding: name)
        if usesCloudflareIPv6DNS {
            try Self.checkSelectedDNSRoutes(current, excluding: name, servers: dnsServers)
        }
        for half in Self.halves {
            let exact = current.routes.filter { !$0.scoped && $0.prefix == half }
            guard !exact.isEmpty, exact.allSatisfy({ !$0.unusable && $0.iface == name }) else { throw CoexistenceIssue.activation }
        }
        // configd can take a moment to elect the temporary DNS service. A config
        // dictionary merely being written is not proof mDNSResponder selected it.
        guard let primary = current.primary, primary.servers == dnsServers, primary.port == 53 else { throw CoexistenceIssue.activation }
        guard Set(dnsSearchDomains).isSubset(of: Set(primary.search)) else { throw CoexistenceIssue.activation }
        for (suffix, servers) in supplementalDNS {
            let matches = current.resolvers.filter { $0.scope == .global && $0.domain == suffix }
            guard !matches.isEmpty else { throw CoexistenceIssue.activation }
            guard matches.allSatisfy({ $0.servers == servers && !$0.mdns && $0.port == 53 &&
                current.splitDNSHasIndependentPath($0, excluding: name) }) else { throw CoexistenceIssue.privateDNS }
        }
        for address in dnsServers {
            let routes = current.bestRoutes(to: address)
            guard !routes.isEmpty, routes.allSatisfy({ !$0.unusable &&
                (preservingVPNDefaultDNS ? current.interfaces[$0.iface] == .pointToPoint && $0.iface != name && $0.prefix.prefixLength > 1 : $0.iface == name)
            }) else { throw CoexistenceIssue.privateDNS }
        }
        // Presence of the old prefix does not prevent a host route from silently
        // switching a protected resolver to a LAN or even a different tunnel.
        for path in protectedDNSPaths {
            let winners = current.bestRoutes(to: path.server, scopedTo: path.scope)
            guard !winners.isEmpty, winners.allSatisfy({ !$0.unusable && $0.iface == path.iface })
            else { throw CoexistenceIssue.privateDNS }
        }
        // Do not pin stale interface names via writes; a Tailscale restart, a removed
        // split domain, or a changed carrier subnet needs an honest re-evaluation.
        let original = Self.splitRules(baseline), now = Self.splitRules(current)
        // Presence alone is insufficient: a newly elected equal-suffix resolver could
        // outrank the original. Refuse a changed mapping instead of gambling on rank.
        for rule in original {
            let competitors = now.filter { $0.scope == rule.scope && $0.domain == rule.domain &&
                (rule.scope == .global || $0.iface == rule.iface) }
            guard competitors.allSatisfy({ original.contains($0) }) else { report("A competing split DNS rule appeared."); throw CoexistenceIssue.changed }
        }
        guard original.isSubset(of: now) else { report("An existing split DNS rule disappeared."); throw CoexistenceIssue.changed }
        guard now.allSatisfy({ current.splitDNSHasIndependentPath($0, excluding: name) }) else { report("A split resolver lost its independent route."); throw CoexistenceIssue.changed }
        let protected = baseline.routes.filter {
            !$0.ephemeral && !$0.scoped && $0.prefix.prefixLength > 1 &&
                baseline.interfaces[$0.iface] == .pointToPoint
        }
        let currentRows = Set(current.routes)
        for old in protected where !currentRows.contains(old) {
            // A new primary service can take the default multicast and limited
            // broadcast role. Require the VPN's own link to remain intact.
            guard old.isLocalHousekeepingLink else {
                report("A protected IPv\(old.prefix.isIPv6 ? 6 : 4) /\(old.prefix.prefixLength) VPN route changed.")
                throw CoexistenceIssue.changed
            }
            var scoped = old
            scoped.scoped = true
            let replacements = currentRows.filter { !$0.scoped && $0.prefix == old.prefix }
            guard current.interfaces[old.iface] == .pointToPoint, currentRows.contains(scoped),
                  replacements.count == 1, let next = replacements.first,
                  next.isLocalHousekeepingLink, next.iface != old.iface, next.gateway != old.gateway,
                  next.iface == name || current.interfaces[next.iface] == .ordinary,
                  !currentRows.contains(where: { !$0.scoped && $0.iface == name && $0.prefix != old.prefix && old.prefix.contains($0.prefix) }) else {
                report(old.prefix.prefixLength == 4 ? "The multicast link lost its protected path." : "The broadcast link lost its protected path.")
                throw CoexistenceIssue.changed
            }
        }
    }
}
