// Reads no system configuration, sets no routes. Network addresses and names are fixtures.
import Foundation

typealias N = CoexistenceNetwork
let io = NativeRouteInventory.self
let base4 = """
Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            192.168.5.1        UGScg               wiredA
127                127.0.0.1          UCS                 loop3
127.0.0.1          127.0.0.1          UH                  loop3
192.168.5          link#6             UCS                 wiredA
100.64/10          link#9             UCS                 private9
172.16.30/24       link#9             UGSc                private9
203.0.113/24       link#9             UGSc                private9
224.0.0/24         link#6             UmCS                wiredA
"""
let base6 = """
Routing tables

Internet6:
Destination        Gateway            Flags               Netif Expire
default            fe80::1%wiredA     UGcg                wiredA
default            fe80::1%private9   UGcIg               private9
::1                ::1                UHL                 loop3
fd7a:115c:a1e0::/48 link#9            UCS                 private9
fe80::%peer2/64    link#7             UCI                 peer2
ff00::/8           link#6             UmCI                wiredA
"""
let baseDNS = """
DNS configuration
resolver #1
  search domain[0] : lab.invalid
  nameserver[0] : 192.168.5.1
  if_index : 6 (wiredA)
resolver #2
  domain : tail.invalid
  nameserver[0] : 100.100.100.100
  flags : Supplemental, Request A records
resolver #3
  domain : local
  options : mdns
DNS configuration (for scoped queries)
resolver #1
  nameserver[0] : 192.168.5.1
  if_index : 6 (wiredA)
"""
let types: [String:N.Kind] = ["wiredA":.ordinary, "loop3":.loopback, "private9":.pointToPoint, "peer2":.ordinary]
func net(_ v4: String = base4, _ v6: String = base6, dns: String = baseDNS) throws -> N {
    try .init(interfaces: types, routes: io.routes(v4, v6:false) + io.routes(v6, v6:true), resolvers: io.resolvers(dns))
}
func installed(_ original: N, _ plan: NativeRouteCoexistence, _ name: String = "virtual30") -> N {
    var n = original
    n.interfaces[name] = .pointToPoint
    for p in NativeRouteCoexistence.halves + [CIDR("10.7.0.1")!, CIDR("fd00:7::1")!] {
        n.routes.append(.init(prefix: p,gateway:"link#21",iface:name,scoped:false,unusable:false,ephemeral:false))
    }
    n.resolvers.insert(.init(servers:plan.dnsServers,search:plan.dnsSearchDomains), at: 0)
    for (suffix, servers) in plan.supplementalDNS { n.resolvers.append(.init(domain:suffix,servers:servers)) }
    return n
}
var count = 0
func check(_ description: String, _ condition: Bool) {
    guard condition else { fatalError(description) }
    count += 1; print("ok — " + description)
}
func refuses(_ description: String, _ issue: CoexistenceIssue, _ op: () throws -> Void) {
    do { try op(); fatalError("accepted: "+description) }
    catch let error as CoexistenceIssue { check(description,error == issue) }
    catch { fatalError("wrong error category") }
}
let b = try net(), p = try NativeRouteCoexistence(b)
check("ordinary Internet DNS uses only the virtual phone resolver", p.dnsServers == ["10.7.0.1"])
check("old LAN search suffixes retain their own resolver", p.supplementalDNS == ["lab.invalid":["192.168.5.1"]])
let active = installed(b,p)
try p.validateAfterActivation(active, interface:"virtual30")
var settleCount = 0
do {
    let t = ContinuousClock.now
    try NativeRouteCoexistence.waitForInitialElection(until:t.advanced(by:.seconds(1)),now:{.now},pause:{_ in}) {
        settleCount += 1
        if settleCount == 1 { throw CoexistenceIssue.changed }
        try p.validateAfterActivation(active, interface:"virtual30")
    }
} catch { print("FAIL: transient election rejected before second complete validation"); exit(1) }
check("revalidates the full policy after election churn", settleCount == 2)
check("unassociated operating-system scoped tunnel default is not an exit node", true)
for (address, name) in [("1.0.0.20","virtual30"),("2001:db8:444::1","virtual30"),("100.100.100.100","private9"),
                        ("fd7a:115c:a1e0::1","private9"),("172.16.30.22","private9"),("203.0.113.1","private9"),
                        ("127.0.0.1","loop3"),("::1","loop3"),("224.0.0.251","wiredA"),("192.168.5.77","wiredA")] {
    check("synthetic longest-prefix selection " + address, active.bestRoutes(to:address).map(\.iface) == [name])
}
check("peer IPv6 link-local keeps its own scope", active.bestRoutes(to:"fe80::11%peer2",scopedTo:"peer2").map(\.iface) == ["peer2"])
check("IPv6 mDNS keeps its own scope", active.bestRoutes(to:"ff02::fb", scopedTo:"wiredA").map(\.iface) == ["wiredA"])
refuses("real exit default is not silently overridden", .fullTunnel) {
    _ = try NativeRouteCoexistence(net(base4 + "\ndefault 100.64.0.1 UGcg private9"))
}
refuses("competing split VPN has a specific conflict", .fullTunnel) {
    _ = try NativeRouteCoexistence(net(base4 + "\n0/1 link#9 USc private9\n128/1 link#9 USc private9"))
}
let many = (0..<8).map { "\n\($0 * 32)/3 link#9 USc private9" }.joined()
refuses("eight public covering VPN aggregates are still an exit node", .fullTunnel) {
    _ = try NativeRouteCoexistence(net(base4+many))
}
refuses("two IPv6 GUA quarters cover the entire global unicast range", .fullTunnel) {
    _ = try NativeRouteCoexistence(net(base4,base6+"\n2000::/4 link#9 USc private9\n3000::/4 link#9 USc private9"))
}
_ = try NativeRouteCoexistence(net(base4+"\n128/2 link#9 USc private9"))
check("one unrelated /2 advertisement alone is not called a full tunnel", true)
refuses("regular /1 cannot be replaced", .overlap) {
    _ = try NativeRouteCoexistence(net(base4 + "\n128/1 link#6 USc wiredA"))
}
refuses("overlap with imported corporate subnet blocks mutation", .overlap) {
    _ = try NativeRouteCoexistence(net(base4 + "\n10/8 link#9 USc private9"))
}
refuses("IPv6 overlaps also block", .overlap) {
    _ = try NativeRouteCoexistence(net(base4,base6 + "\nfd00:7::/64 link#9 USc private9"))
}
refuses("missing DNS server host/subnet route is not assumed to be okay", .privateDNS) {
    _ = try NativeRouteCoexistence(net(base4.replacingOccurrences(of:"100.64/10          link#9             UCS                 private9",with:"")))
}
let primaryVPN = baseDNS.replacingOccurrences(of:"nameserver[0] : 192.168.5.1\n  if_index : 6 (wiredA)",with:"nameserver[0] : 100.100.100.100\n  if_index : 9 (private9)")
refuses("disagreement between bound and unbound DNS ownership is not silently overridden", .privateDNS) {
    _ = try NativeRouteCoexistence(net(dns: primaryVPN.replacingOccurrences(of:"if_index : 9 (private9)",with:"if_index : 6 (wiredA)")))
}
refuses("nonstandard primary DNS port never silently downgraded", .privateDNS) {
    _ = try NativeRouteCoexistence(net(dns: baseDNS.replacingOccurrences(of:"resolver #1\n  search domain",with:"resolver #1\n  port : 853\n  search domain")))
}
let vpn = try net(dns: primaryVPN), v = try NativeRouteCoexistence(vpn)
check("preserve a VPN-owned default DNS without requiring an exit node", v.preservingVPNDefaultDNS && v.dnsServers == ["100.100.100.100"] && v.supplementalDNS.isEmpty)
try v.validateAfterActivation(installed(vpn,v), interface:"virtual30")
var modified = active; modified.routes.removeAll { $0.prefix == CIDR("172.16.30.0/24")! }
refuses("a disappearing advertised subnet forces re-evaluation", .changed) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.resolvers.removeAll { $0.domain == "tail.invalid" }
refuses("vanished split resolver is not silently sent to the phone", .changed) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.resolvers.removeAll { $0.domain == "lab.invalid" }
refuses("publishing a DNS key without resolver election is insufficient", .activation) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.resolvers.append(.init(domain:"lab.invalid",servers:["192.168.5.2"]))
refuses("unexpected resolver competing for a LAN search suffix is rejected", .privateDNS) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.resolvers.append(.init(domain:"tail.invalid",servers:["192.168.5.2"]))
refuses("a second resolver cannot shadow an existing MagicDNS suffix", .changed) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.routes.removeAll { $0.prefix == CIDR("::/1")! }
refuses("partial IPv6 activation is not success", .activation) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.routes += try io.routes(base4 + "\ndefault link#9 UGSc private9",v6:false)
refuses("new full tunnel while connected requires release", .fullTunnel) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.resolvers[0].servers = ["192.168.5.1"]
refuses("selected physical DNS cannot substitute for virtual DNS", .activation) { try p.validateAfterActivation(modified,interface:"virtual30") }
modified = active; modified.routes.removeAll { $0.prefix == CIDR("10.7.0.1/32") }
modified.routes.append(.init(prefix:CIDR("10.7.0.1")!,gateway:"link#6",iface:"wiredA",scoped:false,unusable:false,ephemeral:false))
refuses("non-Topspot takeover of virtual DNS is caught", .overlap) { try p.validateAfterActivation(modified,interface:"virtual30") }
refuses("unparseable inventory is not 'no VPN'", .inventory) { _ = try io.routes("Error producing table",v6:false) }
refuses("malformed scoped DNS is not downgraded to unscoped", .inventory) { _ = try io.resolvers(baseDNS.replacingOccurrences(of:"6 (wiredA)",with:"6")) }
let onlyBLE = try net("Destination Gateway Flags Netif\n127 127.0.0.1 UCS loop3","Destination Gateway Flags Netif\n::1 ::1 UHL loop3",dns:"No DNS configuration available")
let bp = try NativeRouteCoexistence(onlyBLE); try bp.validateAfterActivation(installed(onlyBLE,bp),interface:"virtual30")
check("no physical Wi-Fi default required for a BLE path", true)
// Synthetic no-AP fixture: the VPN stays up but loses the unscoped default-link role.
let noAP = try net("Destination Gateway Flags Netif\n127 127.0.0.1 UCS loop3\n100.64/10 link#9 UCS private9", "Destination Gateway Flags Netif\n::1 ::1 UHL loop3", dns:primaryVPN)
// Reproduce the Mac monitor's all-links-down transition with only utuns.
var evidence = N.AddressEvidence()
for ip in ["127.0.0.1", "169.254.10.1", "0.0.0.0", "::1", "fe80::1", "ff02::1", "fd7a:115c:a1e0::2"] {
    evidence.observe(CIDR(ip)!.bytes)
}
check("local-only addresses cannot prove an uplink", evidence.label == "none")
evidence.observe(CIDR("192.0.2.55")!.bytes)
check("IPv4 evidence independent of default route", evidence.label == "v4")
evidence.observe(CIDR("2001:db8::3")!.bytes)
check("dual-stack evidence", evidence.label == "dual")
var v6Evidence = N.AddressEvidence()
v6Evidence.observe(CIDR("fd12::1")!.bytes)
check("other ULA is visible", v6Evidence.label == "v6")
var indexed = noAP
indexed.ordinaryAddresses = .init()
indexed.packets["private9"] = .init(index: 9, sent: 0, received: 0)
let missingLink = try NativeRouteCoexistence(indexed)
check("tunnel-only Tailscale route needs a visible link", missingLink.needsVPNLink(in: indexed, excluding: nil))
var connected = vpn
connected.packets = indexed.packets
connected.ordinaryAddresses = .init()
let connectedPlan = try NativeRouteCoexistence(connected)
check("ordinary uplink is left untouched", !connectedPlan.needsVPNLink(in: connected, excluding: nil))
check("wireless disappearance during routing needs a link", connectedPlan.needsVPNLink(in: installed(indexed,missingLink), excluding: "virtual30"))
check("no overlay no extra interface", !bp.needsVPNLink(in: onlyBLE, excluding: nil))
var occupied = indexed
occupied.routes += try io.routes("Destination Gateway Flags Netif\n10.83/16 link#6 UCS wiredA", v6:false)
check("do not shadow existing private routes", !missingLink.needsVPNLink(in: occupied, excluding: nil))
var different = indexed
different.routes.removeAll { $0.prefix == CIDR("100.64.0.0/10") }
check("CGNAT range must still be present", !missingLink.needsVPNLink(in: different, excluding: nil))
var ordinary = indexed
ordinary.routes = ordinary.routes.map { var route = $0; if route.iface == "private9" { route.iface = "wiredA" }; return route }
check("an ordinary CGNAT range is not a VPN", !missingLink.needsVPNLink(in: ordinary, excluding: nil))
var otherDNS = indexed
otherDNS.resolvers = [.init(servers: ["100.100.100.100"], iface: "wiredA")]
check("wrong resolver interface cannot identify the overlay", !missingLink.needsVPNLink(in: otherDNS, excluding: nil))
otherDNS.resolvers = [.init(servers: ["100.100.100.100"], iface: "private9", scope: .scoped)]
check("scoped-only resolver is not global overlay evidence", !missingLink.needsVPNLink(in: otherDNS, excluding: nil))
otherDNS.resolvers = [.init(servers: ["100.100.100.100"], port: 9999)]
check("a custom DNS port is not overlay evidence", !missingLink.needsVPNLink(in: otherDNS, excluding: nil))
var replaced = indexed
replaced.packets["private9"] = .init(index: 12, sent: 0, received: 1)
var originalOverlay = indexed
originalOverlay.packets["private9"] = .init(index: 9, sent: 0, received: 1)
let originalPlan = try NativeRouteCoexistence(originalOverlay)
check("do not act on replacement tunnel", !originalPlan.needsVPNLink(in: replaced, excluding: nil))
var lost = indexed
lost.packets = [:]
check("lost interface index not proof of continuity", !originalPlan.needsVPNLink(in: lost, excluding: nil))
check("stable identity still eligible", originalPlan.needsVPNLink(in: originalOverlay, excluding: nil))
var addressed = indexed
addressed.ordinaryAddresses = evidence
check("ordinary addresses with no default still block the link", !missingLink.needsVPNLink(in: addressed, excluding: nil))
addressed.ordinaryAddresses = nil
check("no inventory is not evidence of no uplink", !missingLink.needsVPNLink(in: addressed, excluding: nil))
let unindexed = try NativeRouteCoexistence(lost)
check("no identity evidence is not a lease", !unindexed.needsVPNLink(in: lost, excluding: nil))
func vpnRows(_ rows: String) throws -> [N.Route] {
    try io.routes("Destination Gateway Flags Netif\n" + rows, v6:false)
}
for prefix in ["160/4", "198.51.100.42/32", "224.0.0/4", "255.255.255.255/32"] {
    var advertised = noAP
    advertised.routes += try vpnRows("\(prefix) link#9 UCS private9")
    let plan = try NativeRouteCoexistence(advertised)
    let missing = installed(noAP,plan)
    refuses("missing VPN \(prefix) remains protected", .changed) {
        try plan.validateAfterActivation(missing,interface:"virtual30")
    }
    for rows in ["\(prefix) link#21 UCS virtual30", "\(prefix) link#9 UCSI private9", "\(prefix) link#8 UCSI private9\n\(prefix) link#21 UCS virtual30", "\(prefix) link#9 UCSI private9\n\(prefix) 192.0.2.1 UCS virtual30"] {
        var wrong = missing
        wrong.routes += try vpnRows(rows)
        refuses("reject incomplete or redirected \(prefix)", .changed) {
            try plan.validateAfterActivation(wrong,interface:"virtual30")
        }
    }
    for target in ["link#21 UCS virtual30", "link#6 UCS wiredA"] {
        var moved = missing
        moved.routes += try vpnRows("\(prefix) link#9 UCSI private9\n\(prefix) \(target)")
        if prefix == "160/4" || prefix == "198.51.100.42/32" {
            refuses("no unicast VPN diversion \(prefix)", .changed) { try plan.validateAfterActivation(moved,interface:"virtual30") }
        } else {
            try plan.validateAfterActivation(moved,interface:"virtual30")
            check("scoped original and new direct owner: \(prefix) \(target)", true)
        }
    }
}
let validAnswer: [UInt8] = [0x12,0x34,0x81,0x80,0,1,0,1,0,0,0,0,0,0,6,0,1,192,12,0,6,0,1,0,0,0,1,0,26,1,97,0,1,98,0] + Array(repeating:0,count:20)
check("complete matching SOA answer accepted", NativeDNSVerification.answers(validAnswer,id:0x1234))
for (name, index, value) in [("wrong id",1,1),("truncated flag",2,131),("NXDOMAIN",3,131),("no answers",7,0),("wrong question",14,2),("truncated data",28,90),("forward pointer",18,255)] {
    var bytes = validAnswer; bytes[index] = UInt8(value)
    check(name + " does not verify DNS", !NativeDNSVerification.answers(bytes,id:0x1234))
}
// Independent wire fixtures for the same-resolver fallback, not a live DNS lookup.
let addressQuestion: [UInt8] = [7] + Array("example".utf8) + [3] + Array("org".utf8) + [0,0,1,0,1]
let addressProbe = NativeDNSVerification.addressQuery(id:0xabcd)
check("fallback asks one example.org IN A question with supplied ID",
      addressProbe.count >= 12 + addressQuestion.count && addressProbe.prefix(2).elementsEqual([0xab,0xcd]) &&
      addressProbe[2] & 0xf8 == 0 && addressProbe[4...5].elementsEqual([0,1]) &&
      addressProbe[12..<(12 + addressQuestion.count)].elementsEqual(addressQuestion))
let addressHeader: [UInt8] = [0xab,0xcd,0x81,0x80,0,1,0,1,0,0,0,0]
let addressRecord: [UInt8] = [0xc0,12,0,1,0,1,0,0,0,60,0,4,93,184,216,34]
let addressReply = addressHeader + addressQuestion + addressRecord
check("matching compressed IN A answer accepted", NativeDNSVerification.answersAddress(addressReply,id:0xabcd))
check("every truncated A reply rejected", addressReply.indices.allSatisfy { end in
    !NativeDNSVerification.answersAddress(Array(addressReply.prefix(end)),id:0xabcd)
})
let owner = addressHeader.count + addressQuestion.count
for ip: [UInt8] in [[127,0,0,1],[192,0,2,1],[10,0,0,1],[0,0,0,0]] {
    check("nonpublic answer cannot establish public readiness", !NativeDNSVerification.answersAddress(Array(addressReply.dropLast(4)) + ip,id:0xabcd))
}
for (name, index, value) in [("wrong ID",1,0xce),("TC set",2,0x83),("error with A data",3,0x82),
                             ("wrong name",13,120),
                             ("wrong question type",owner-3,28),("wrong question class",owner-1,3),
                             ("unrelated org owner",owner+1,20),("wrong answer type",owner+3,16),
                             ("wrong answer class",owner+5,3),("invalid A length",owner+11,3)] {
    var bytes = addressReply; bytes[index] = UInt8(value)
    check(name + " rejected for A fallback", !NativeDNSVerification.answersAddress(bytes,id:0xabcd))
}
for (name, code) in [("NODATA",0),("NXDOMAIN",3),("REFUSED",5)] {
    var bytes = addressHeader + addressQuestion; bytes[7] = 0; bytes[3] |= UInt8(code)
    check(name + " cannot verify A fallback", !NativeDNSVerification.answersAddress(bytes,id:0xabcd))
}
if let text = ProcessInfo.processInfo.environment["TOPSPOT_FIXTURE_PORT"], let port = UInt16(text) {
    let replied = NativeDNSVerification.exchange(server:"127.0.0.1",port:port,deadline:ContinuousClock.now.advanced(by:.seconds(2)))
    check("real query and matching response over exclusively owned UDP socket", replied)
    let refused = NativeDNSVerification.exchange(server:"127.0.0.1",port:port,deadline:ContinuousClock.now.advanced(by:.milliseconds(250)))
    check("DNS REFUSED is not proof of usable resolution", !refused)
}
let start = ContinuousClock.now
var tick = 0, seen = 0
try NativeRouteCoexistence.waitForInitialElection(until:start.advanced(by:.seconds(1)),now:{start.advanced(by:.milliseconds(tick))},pause:{ tick += Int(($0*1000).rounded()) }) {
    seen += 1; if seen < 3 { throw CoexistenceIssue.activation }
}
check("initial configd election can converge without restarting the engine", seen == 3 && tick == 240)
tick = 0; seen = 0
refuses("initial election stops immediately on incompatible VPN", .fullTunnel) { try NativeRouteCoexistence.waitForInitialElection(until:start.advanced(by:.seconds(1)),now:{start},pause:{ _ in fatalError("conflict was retried") }) { seen += 1; throw CoexistenceIssue.fullTunnel } }
check("private and foreign routes are never retried into acceptance", seen == 1)
refuses("abandoned election bounded by one deadline", .activation) { try NativeRouteCoexistence.waitForInitialElection(until:start.advanced(by:.milliseconds(300)),now:{ start.advanced(by:.milliseconds(tick)) },pause:{tick += Int(($0*1000).rounded())}) { throw CoexistenceIssue.activation } }
check("synthetic deadline reached exactly once", tick == 300)
let sid = "B56C2412-E8B7-4B68-9372-E077A05B6637", receipt = NativeRouteRemoval.Receipt(interface:"utun23",index:41,serviceID:"B56C2412-E8B7-4B68-9372-E077A05B6637")!
check("owned interface and own keys absent", receipt.absent(interfaces:[("en4",7)],keys:[]))
check("reused kernel name does not prove removal", !receipt.absent(interfaces:[("utun23",53)],keys:[]))
check("reused kernel index does not prove removal", !receipt.absent(interfaces:[("utun13",41)],keys:[]))
check("unreadable config is not success", !receipt.absent(interfaces:[("en4",7)],keys:nil))
check("surviving supplemental DNS blocks removal", !receipt.absent(interfaces:[("en4",7)],keys:["State:/Network/Service/" + sid + "-dns-3/DNS"]))
check("cannot check an untrusted regex identifier", NativeRouteRemoval.Receipt(interface:"utun1",index:4,serviceID:".*") == nil)
let pattern = try NSRegularExpression(pattern:receipt.keysPattern)
for (suffix,match) in [("",true),("/IPv4",true),("/DNS",true),("-dns-2/DNS",true),("-dns-11",true),("-other/DNS",false)] {
    let key = "State:/Network/Service/" + sid + suffix
    check("receipt namespace " + suffix, (pattern.firstMatch(in:key,range:NSRange(key.startIndex...,in:key)) != nil) == match)
}
// Explicit opt-in Cloudflare IPv6 resolver policy (no live sockets or system changes).
let cf6 = "2606:4700:4700::1111"
check("default policy does not opt into Cloudflare IPv6",
      !p.usesCloudflareIPv6DNS && p.dnsFailure == .dnsResponse)
let pExplicitOff = try NativeRouteCoexistence(b, useCloudflareIPv6: false)
check("explicit false preserves default virtual resolver",
      pExplicitOff.dnsServers == ["10.7.0.1"] && !pExplicitOff.usesCloudflareIPv6DNS &&
      !pExplicitOff.preservingVPNDefaultDNS && pExplicitOff.dnsFailure == .dnsResponse &&
      pExplicitOff.dnsSearchDomains == p.dnsSearchDomains && pExplicitOff.supplementalDNS == p.supplementalDNS)
let defaultWithCF6Route = try net(base4, base6 + "\n\(cf6) link#6 UCS wiredA")
_ = try NativeRouteCoexistence(defaultWithCF6Route)
check("default mode ignores unrelated more-specific route to optional IPv6 resolver", true)

var probed: [(String, UInt16)] = []
var validateEvents: [String] = []
refuses("default failed probe throws ordinary relay error with no fallback", .dnsResponse) {
    probed = []; validateEvents = []
    try p.verifyResolverResponse(interface: "virtual30",
        validate: { validateEvents.append($0) },
        probe: { host, port, _ in probed.append((host, port)); return false })
}
check("default verification probes only 10.7.0.1:53 after validation",
      validateEvents == ["virtual30"] && probed.count == 1 && probed[0] == ("10.7.0.1", 53))

let p6 = try NativeRouteCoexistence(b, useCloudflareIPv6: true)
check("opted-in non-VPN policy selects only Cloudflare IPv6",
      p6.dnsServers == [cf6] && p6.usesCloudflareIPv6DNS && !p6.preservingVPNDefaultDNS &&
      p6.dnsFailure == .ipv6DNSResponse && p6.dnsFailure != .dnsResponse && p6.dnsFailure != .vpnDNSResponse &&
      !p6.dnsFailure.rawValue.contains(cf6) && !p6.dnsFailure.rawValue.contains("10.7.0.1") &&
      p6.dnsFailure.rawValue != CoexistenceIssue.dnsResponse.rawValue &&
      p6.dnsFailure.rawValue != CoexistenceIssue.vpnDNSResponse.rawValue)
check("opted-in non-VPN policy preserves LAN search suffix supplemental DNS",
      p6.dnsSearchDomains == ["lab.invalid"] && p6.supplementalDNS == ["lab.invalid": ["192.168.5.1"]])
let active6 = installed(b, p6)
try p6.validateAfterActivation(active6, interface: "virtual30")
check("opted-in Cloudflare IPv6 routes over virtual30 via ::/1",
      active6.bestRoutes(to: cf6).map(\.iface) == ["virtual30"])

probed = []; validateEvents = []
try p6.verifyResolverResponse(interface: "virtual30",
    validate: { validateEvents.append($0) },
    probe: { host, port, _ in probed.append((host, port)); return true })
check("opted-in verification probes only Cloudflare IPv6 port 53 and revalidates",
      validateEvents == ["virtual30", "virtual30"] && probed.count == 1 && probed[0] == (cf6, 53))

refuses("opted-in failed probe throws distinct IPv6 relay error with no fallback", .ipv6DNSResponse) {
    probed = []; validateEvents = []
    try p6.verifyResolverResponse(interface: "virtual30",
        validate: { validateEvents.append($0) },
        probe: { host, port, _ in probed.append((host, port)); return false })
}
check("opted-in failed verification probes only Cloudflare IPv6 port 53",
      validateEvents == ["virtual30"] && probed.count == 1 && probed[0] == (cf6, 53))

refuses("failed pre-probe validation prevents probing Cloudflare IPv6", .activation) {
    probed = []
    try p6.verifyResolverResponse(interface: "virtual30",
        validate: { _ in throw CoexistenceIssue.activation },
        probe: { host, port, _ in probed.append((host, port)); return true })
}
check("no probe runs when pre-probe validation fails", probed.isEmpty)

var calls6 = 0
refuses("post-probe route hijack still fails closed", .overlap) {
    calls6 = 0
    try p6.verifyResolverResponse(interface: "virtual30",
        validate: { _ in calls6 += 1; if calls6 == 2 { throw CoexistenceIssue.overlap } },
        probe: { _, _, _ in true })
}

for badServers in [["10.7.0.1"], [cf6, "10.7.0.1"], ["192.168.5.1"]] {
    var bad = active6; bad.resolvers[0].servers = badServers
    refuses("opted-in rejects mismatched elected resolver \(badServers.joined(separator: ","))", .activation) {
        try p6.validateAfterActivation(bad, interface: "virtual30")
    }
}
var bad6 = active6; bad6.resolvers[0].port = 853
refuses("opted-in rejects nonstandard elected DNS port", .activation) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
bad6 = active6; bad6.routes.removeAll { $0.prefix == CIDR("::/1")! }
refuses("opted-in rejects missing ::/1 route", .activation) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}

// No DNS / no AP with explicit opt-in.
let bp6 = try NativeRouteCoexistence(onlyBLE, useCloudflareIPv6: true)
check("no DNS and no AP allows opted-in Cloudflare IPv6",
      bp6.dnsServers == [cf6] && bp6.usesCloudflareIPv6DNS && !bp6.preservingVPNDefaultDNS &&
      bp6.dnsSearchDomains.isEmpty && bp6.supplementalDNS.isEmpty)
try bp6.validateAfterActivation(installed(onlyBLE, bp6), interface: "virtual30")
let noAPSplitOnly = try net(
    "Destination Gateway Flags Netif\n127 127.0.0.1 UCS loop3\n100.64/10 link#9 UCS private9",
    "Destination Gateway Flags Netif\n::1 ::1 UHL loop3",
    dns: "DNS configuration\nresolver #1\n  domain : tail.invalid\n  nameserver[0] : 100.100.100.100\n  flags : Supplemental, Request A records")
let sp6 = try NativeRouteCoexistence(noAPSplitOnly, useCloudflareIPv6: true)
check("no AP with split-only VPN DNS uses opted-in Cloudflare IPv6 for global DNS",
      sp6.dnsServers == [cf6] && sp6.usesCloudflareIPv6DNS && !sp6.preservingVPNDefaultDNS)
try sp6.validateAfterActivation(installed(noAPSplitOnly, sp6), interface: "virtual30")
refuses("no DNS still fails closed on pre-publish Cloudflare IPv6 route conflict", .overlap) {
    _ = try NativeRouteCoexistence(try net(
        "Destination Gateway Flags Netif\n127 127.0.0.1 UCS loop3",
        "Destination Gateway Flags Netif\n::1 ::1 UHL loop3\n\(cf6) link#6 UCS wiredA",
        dns: "No DNS configuration available"), useCloudflareIPv6: true)
}

// VPN precedence even when opted in.
let vpn6 = try NativeRouteCoexistence(vpn, useCloudflareIPv6: true)
check("VPN global DNS takes precedence over opted-in Cloudflare IPv6",
      vpn6.preservingVPNDefaultDNS && !vpn6.usesCloudflareIPv6DNS &&
      vpn6.dnsServers == ["100.100.100.100"] && vpn6.supplementalDNS.isEmpty &&
      vpn6.dnsFailure == .vpnDNSResponse)
try vpn6.validateAfterActivation(installed(vpn, vpn6), interface: "virtual30")
refuses("VPN failed probe throws VPN error with no fallback to Cloudflare IPv6", .vpnDNSResponse) {
    probed = []; validateEvents = []
    try vpn6.verifyResolverResponse(interface: "virtual30",
        validate: { validateEvents.append($0) },
        probe: { host, port, _ in probed.append((host, port)); return false })
}
check("VPN verification probes only VPN resolver port 53",
      validateEvents == ["virtual30"] && probed.count == 1 && probed[0] == ("100.100.100.100", 53))
let noAPVPN6 = try NativeRouteCoexistence(noAP, useCloudflareIPv6: true)
check("no AP VPN global DNS stays preserved even when opted in",
      noAPVPN6.preservingVPNDefaultDNS && !noAPVPN6.usesCloudflareIPv6DNS &&
      noAPVPN6.dnsServers == ["100.100.100.100"] && noAPVPN6.dnsFailure == .vpnDNSResponse)
let vpnWithCF6Route = try net(base4, base6 + "\n\(cf6) link#9 UCS private9", dns: primaryVPN)
let vpnWithCF6Plan = try NativeRouteCoexistence(vpnWithCF6Route, useCloudflareIPv6: true)
check("VPN global DNS is not blocked by VPN route to Cloudflare IPv6",
      vpnWithCF6Plan.preservingVPNDefaultDNS && !vpnWithCF6Plan.usesCloudflareIPv6DNS &&
      vpnWithCF6Plan.dnsServers == ["100.100.100.100"])
try vpnWithCF6Plan.validateAfterActivation(installed(vpnWithCF6Route, vpnWithCF6Plan), interface: "virtual30")
let vpnOwnsCF6DNS = baseDNS.replacingOccurrences(
    of: "nameserver[0] : 192.168.5.1\n  if_index : 6 (wiredA)",
    with: "nameserver[0] : \(cf6)\n  if_index : 9 (private9)")
let vpnOwnsCF6Net = try net(base4, base6 + "\n\(cf6) link#9 UCS private9", dns: vpnOwnsCF6DNS)
let vpnOwnsCF6Plan = try NativeRouteCoexistence(vpnOwnsCF6Net, useCloudflareIPv6: true)
check("VPN owning Cloudflare IPv6 itself keeps VPN precedence and error",
      vpnOwnsCF6Plan.preservingVPNDefaultDNS && !vpnOwnsCF6Plan.usesCloudflareIPv6DNS &&
      vpnOwnsCF6Plan.dnsServers == [cf6] && vpnOwnsCF6Plan.dnsFailure == .vpnDNSResponse)
try vpnOwnsCF6Plan.validateAfterActivation(installed(vpnOwnsCF6Net, vpnOwnsCF6Plan), interface: "virtual30")

// Loopback, nonstandard port, and ownership disagreement protections stay intact when opted in.
for (label, dnsText) in [
    ("IPv4 loopback", baseDNS.replacingOccurrences(of: "nameserver[0] : 192.168.5.1\n  if_index : 6 (wiredA)", with: "nameserver[0] : 127.0.0.1\n  if_index : 3 (loop3)")),
    ("IPv6 loopback", baseDNS.replacingOccurrences(of: "nameserver[0] : 192.168.5.1\n  if_index : 6 (wiredA)", with: "nameserver[0] : ::1\n  if_index : 3 (loop3)")),
    ("nonstandard DNS port", baseDNS.replacingOccurrences(of: "resolver #1\n  search domain", with: "resolver #1\n  port : 853\n  search domain")),
    ("bound/unbound VPN mismatch", primaryVPN.replacingOccurrences(of: "if_index : 9 (private9)", with: "if_index : 6 (wiredA)"))
] {
    refuses("opted-in preserves \(label) protection", .privateDNS) {
        _ = try NativeRouteCoexistence(net(dns: dnsText), useCloudflareIPv6: true)
    }
}

// Misrouting: conflicting more-specific non-relay paths fail closed before publishing and after activation.
for (label, row) in [
    ("host route on wiredA", "\(cf6) link#6 UCS wiredA"),
    ("/48 route on private9", "2606:4700:4700::/48 link#9 UGSc private9"),
    ("covering /4 on private9", "2000::/4 link#9 USc private9"),
    ("reject route on loop3", "\(cf6) ::1 UHR loop3")
] {
    refuses("pre-publish conflicting \(label) fails closed", .overlap) {
        _ = try NativeRouteCoexistence(net(base4, base6 + "\n" + row), useCloudflareIPv6: true)
    }
    var hijacked = active6
    hijacked.routes += try io.routes("Destination Gateway Flags Netif\n" + row, v6: true)
    refuses("post-activation conflicting \(label) fails closed", .overlap) {
        try p6.validateAfterActivation(hijacked, interface: "virtual30")
    }
}
var unusableCF6 = active6
unusableCF6.routes.append(.init(prefix: CIDR(cf6)!, gateway: "link#21", iface: "virtual30", scoped: false, unusable: true, ephemeral: false))
refuses("unusable route to Cloudflare IPv6 on relay interface fails closed", .privateDNS) {
    try p6.validateAfterActivation(unusableCF6, interface: "virtual30")
}
let scopedCF6 = try net(base4, base6 + "\n\(cf6) link#6 UCSI wiredA")
let scopedCF6Plan = try NativeRouteCoexistence(scopedCF6, useCloudflareIPv6: true)
let scopedCF6Active = installed(scopedCF6, scopedCF6Plan)
try scopedCF6Plan.validateAfterActivation(scopedCF6Active, interface: "virtual30")
check("scoped-only non-relay route does not hijack unbound Cloudflare IPv6",
      scopedCF6Active.bestRoutes(to: cf6).map(\.iface) == ["virtual30"])

// Split DNS and search suffix protections stay intact when opted in.
bad6 = active6; bad6.resolvers.removeAll { $0.domain == "lab.invalid" }
refuses("opted-in rejects missing LAN search supplemental rule", .activation) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
bad6 = active6
if let idx = bad6.resolvers.firstIndex(where: { $0.domain == "lab.invalid" }) {
    bad6.resolvers[idx].servers = [cf6]
}
refuses("opted-in rejects sending LAN search suffix to Cloudflare IPv6", .privateDNS) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
bad6 = active6; bad6.resolvers.append(.init(domain: "lab.invalid", servers: ["192.168.5.2"]))
refuses("opted-in rejects competing LAN search resolver", .privateDNS) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
bad6 = active6; bad6.resolvers.removeAll { $0.domain == "tail.invalid" }
refuses("opted-in rejects vanished split DNS resolver", .changed) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
bad6 = active6; bad6.resolvers.append(.init(domain: "tail.invalid", servers: ["192.168.5.2"]))
refuses("opted-in rejects shadowed split DNS resolver", .changed) {
    try p6.validateAfterActivation(bad6, interface: "virtual30")
}
refuses("opted-in rejects missing split DNS route", .privateDNS) {
    _ = try NativeRouteCoexistence(
        net(base4.replacingOccurrences(of: "100.64/10          link#9             UCS                 private9", with: "")),
        useCloudflareIPv6: true)
}
// A VPN can keep every advertised route while a more specific row wins.
func shadowResolver(_ network: N, via iface: String, scoped: Bool = false) -> N {
    var changed = network
    changed.interfaces["other"] = .pointToPoint
    changed.routes.append(.init(prefix: CIDR("100.100.100.100")!, gateway: "link#19",
                                iface: iface, scoped: scoped, unusable: false, ephemeral: false))
    return changed
}
refuses("split resolver cannot move to LAN behind an intact VPN prefix", .privateDNS) {
    try p.validateAfterActivation(shadowResolver(active, via: "wiredA"), interface: "virtual30")
}
refuses("do not publish or probe a VPN resolver via another tunnel at startup", .privateDNS) {
    _ = try NativeRouteCoexistence(shadowResolver(vpn, via: "other"))
}
let vpnActive = installed(vpn, v)
refuses("a second tunnel cannot take the VPN default resolver", .privateDNS) {
    try v.validateAfterActivation(shadowResolver(vpnActive, via: "other"), interface: "virtual30")
}
try p.validateAfterActivation(shadowResolver(active, via: "private9"), interface: "virtual30")
try p.validateAfterActivation(shadowResolver(active, via: "wiredA", scoped: true), interface: "virtual30")
try v.validateAfterActivation(vpnActive, interface: "virtual30")
check("same-link host route, unrelated scoped row and recovery remain valid", true)
// Replay a single VPN on an IPv4-only underlay. No endpoint or live probe.
var before = b
before.routes.removeAll { $0.prefix == CIDR("::/0") && !$0.scoped }
let replay = try NativeRouteCoexistence(before)
var during = installed(before, replay)
for i in during.routes.indices where during.routes[i].prefix == CIDR("0.0.0.0/0") {
    during.routes[i].scoped = true
}
during.resolvers[0].iface = "virtual30"
var watch = VPNPathObservation(replay, now: start)
func observe(_ seconds: Int, sent: UInt32, received: UInt32, index: UInt32 = 9) throws -> String? {
    during.packets["private9"] = .init(index: index, sent: sent, received: received)
    try replay.validateAfterActivation(during, interface: "virtual30")
    return watch.sample(during, own: "virtual30", now: start.advanced(by: .seconds(seconds)),
                        primary: { $0 ? "unrelated-secret" : "virtual30" })
}
check("only sanitized election and packet classes leave the observer",
      try observe(0, sent: 1, received: 1) == "vpn-packets=unknown original-default4=scoped-only primary4=relay primary6=other dns-binding=relay ordinary-addresses=unknown")
check("no heartbeat log flood", try observe(15, sent: 2, received: 2) == nil)
during.ordinaryAddresses = evidence
check("early traffic in both directions", try observe(30, sent: 2, received: 2)?.contains("packets=both") == true)
check("unchanged election with only outbound VPN traffic remains observable, not a forced disconnect",
      try observe(210, sent: 20, received: 2) == "vpn-packets=out-only original-default4=scoped-only primary4=relay primary6=other dns-binding=relay ordinary-addresses=dual")
check("traffic resumes", try observe(240, sent: 22, received: 6)?.contains("packets=both") == true)
check("interface reuse is not traffic", try observe(270, sent: 30, received: 9, index: 10)?.contains("packets=unknown") == true)
check("counter reset is not traffic", try observe(300, sent: 0, received: 0, index: 10)?.contains("packets=unknown") == true)
for second in stride(from: 330, through: 450, by: 30) { _ = try observe(second, sent: 0, received: 0) }
check("observation count is bounded", try observe(480, sent: 1, received: 1) == nil)
var inactive = VPNPathObservation(try NativeRouteCoexistence(onlyBLE), now: start)
check("no unrelated primary reads for a relay-only baseline",
      inactive.sample(during, own: "virtual30", now: start, primary: { _ in fatalError() }) == nil)
var multiple = before
multiple.interfaces["other"] = .pointToPoint
multiple.routes.append(.init(prefix: CIDR("198.51.100.0/24")!, gateway: "link#19", iface: "other",
                             scoped: false, unusable: false, ephemeral: false))
var dnsWatch = VPNPathObservation(try NativeRouteCoexistence(multiple), now: start)
check("the unique VPN carrying protected DNS remains observable alongside unrelated interfaces",
      dnsWatch.sample(during, own: "virtual30", now: start, primary: { _ in "private9" })?.contains("primary4=vpn") == true)
print("\(count) assertions passed.")