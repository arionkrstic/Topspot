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

// Synthetic macOS election: private9 retains scoped rows on its original link.
// wiredA models the physical owner; virtual30 models activation without an AP.
let noAP = try net("""
Destination Gateway Flags Netif
127 127.0.0.1 UCS loop3
100.64/10 link#9 UCS private9
""", "Destination Gateway Flags Netif\n::1 ::1 UHL loop3", dns:primaryVPN)
func vpnRows(_ rows: String) throws -> [N.Route] {
    try io.routes("Destination Gateway Flags Netif\n" + rows, v6:false)
}
let election = try vpnRows("224/4 link#9 UmCS private9\n255.255.255.255 link#9 UCS private9")
let scopedElection = try vpnRows("224/4 link#9 UmCSI private9\n255.255.255.255 link#9 UCSI private9")
var beforeElection = noAP
beforeElection.routes += election
let electionPlan = try NativeRouteCoexistence(beforeElection)
let unchanged = installed(beforeElection,electionPlan)
try electionPlan.validateAfterActivation(unchanged,interface:"virtual30")
for prefix in ["160/4", "198.51.100.42/32"] {
    var advertised = beforeElection
    advertised.routes += try vpnRows("\(prefix) link#9 UCS private9")
    let plan = try NativeRouteCoexistence(advertised)
    refuses("disappearing unicast VPN \(prefix) remains protected", .changed) {
        try plan.validateAfterActivation(unchanged,interface:"virtual30")
    }
    var diverted = unchanged
    diverted.routes += try vpnRows("\(prefix) link#9 UCSI private9\n\(prefix) link#21 UCS virtual30")
    refuses("re-scoping cannot divert unicast VPN \(prefix)", .changed) {
        try plan.validateAfterActivation(diverted,interface:"virtual30")
    }
}
let electedRows = try vpnRows("224/4 link#21 UmCS virtual30\n255.255.255.255 link#21 UCS virtual30")
for (old, new) in zip(election,electedRows) {
    var missing = unchanged
    missing.routes.removeAll { $0 == old }
    refuses("link route \(old.prefix) cannot simply disappear", .changed) {
        try electionPlan.validateAfterActivation(missing,interface:"virtual30")
    }
    var retained = old
    retained.scoped = true
    var changedLink = retained, indirect = new
    changedLink.gateway = "link#8"
    indirect.gateway = "192.0.2.1"
    for (label, rows) in [("missing original", [new]), ("missing unscoped owner", [retained]),
                          ("changed original link", [changedLink, new]), ("indirect replacement", [retained, indirect])] {
        var wrong = missing
        wrong.routes += rows
        refuses("\(old.prefix) election rejects \(label)", .changed) {
            try electionPlan.validateAfterActivation(wrong,interface:"virtual30")
        }
    }
}
let physicalRows = try vpnRows("224/4 link#6 UmCS wiredA\n255.255.255.255 link#6 UCS wiredA")
var rejectedOwners: [String] = []
for rows in [electedRows, physicalRows] {
    var elected = installed(noAP,electionPlan)
    elected.routes += scopedElection + rows
    do { try electionPlan.validateAfterActivation(elected,interface:"virtual30") }
    catch CoexistenceIssue.changed { rejectedOwners.append(rows[0].iface) }
}
check("VPN retains scoped multicast and limited broadcast; unexpected .changed for \(rejectedOwners)", rejectedOwners.isEmpty)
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
print("\(count) assertions passed.")
