import Foundation
func hex(_ s: String) -> [UInt8] {
    precondition(s.count.isMultiple(of: 2))
    return stride(from: 0, to: s.count, by: 2).map {
        UInt8(s[s.index(s.startIndex, offsetBy: $0)..<s.index(s.startIndex, offsetBy: $0 + 2)], radix: 16)!
    }
}
let host = hex("020000000001"), gateway = hex("020000000002")
let v4 = hex("45000021002a400040114e6bc0000201c6336402002a0063000dcf3d68656c6c6f")
let r4 = hex("45000021002a400040114e6bc6336402c00002010063002a000dcf3d68656c6c6f")
let v6 = hex("600000000019064020010db800000000000000000000000120010db8000100000000000000000002002a00630000000100000000500200400fc8000068656c6c6f")
let r6 = hex("600000000019064020010db800010000000000000000000220010db80000000000000000000000010063002a0000000100000000500200400fc8000068656c6c6f")
let expected4 = hex("c6336402"), expected6 = hex("20010db8000100000000000000000002")
let boundary = FrameBoundary(hostMAC: host, nextHopMAC: gateway, host4: hex("c0000201"), host6: hex("20010db8000000000000000000000001"), remote4:expected4, remote6:expected6, mtu: 1500)!
var checks = 0
func check(_ name: String, _ condition: Bool) {
    checks += 1; if !condition { fatalError("failed: \(name)") }
}
let f4 = gateway + host + [8,0] + v4, f6 = gateway + host + [0x86,0xdd] + v6
let flow4 = try! boundary.openFlow(f4), flow6 = try! boundary.openFlow(f6)
for (f,p) in [(f4,v4),(f6,v6)] {
    check("outbound exact IP bytes", (try? boundary.outboundIP(f)).map(Array.init) == p)
    for n in 0..<f.count {
        check("reject truncation", (try? boundary.outboundIP(Array(f.prefix(n)))) == nil)
    }
}
check("inbound v4 wraps and swaps MACs", (try? boundary.returnFrame(r4, matching: flow4)) == host + gateway + [8,0] + r4)
check("inbound v6", (try? boundary.returnFrame(r6, matching: flow6)) == host + gateway + [0x86,0xdd] + r6)
check("honor legal padding, do not emit it", (try? boundary.outboundIP(f4 + [UInt8](repeating: 0xAB, count: 60-f4.count))).map(Array.init) == v4)
check("long trailer refused", (try? boundary.outboundIP(f4 + [UInt8](repeating:0,count:61-f4.count))) == nil)
check("excess return length refused", (try? boundary.returnFrame(r4+[0], matching: flow4)) == nil)
check("bounded input", (try? boundary.outboundIP([UInt8](repeating: 0, count: 1515))) == nil)
check("refuse alternate source MAC", (try? boundary.outboundIP(gateway + gateway + [8,0] + v4)) == nil)
check("refuse other destination MAC", (try? boundary.outboundIP(host + host + [8,0] + v4)) == nil)
check("refuse broadcast", (try? boundary.outboundIP([UInt8](repeating:255,count:6)+host+[8,0]+v4)) == nil)
check("reject ARP, VLAN and link-control EtherTypes", [[8,6],[0x81,0],[0x88,0xcc]].allSatisfy { (try? boundary.outboundIP(gateway+host+$0+v4)) == nil })
check("wrong EtherType", (try? boundary.outboundIP(gateway+host+[8,0]+v6)) == nil)
check("not another host's IP", (try? boundary.outboundIP(gateway+host+[8,0]+r4)) == nil)
check("return address owned", (try? boundary.returnFrame(v6, matching: flow6)) == nil)
check("v4 header checksum", (try? boundary.outboundIP(changed(f4,24))) == nil)
check("v4 UDP checksum", (try? boundary.outboundIP(changed(f4,f4.count-1))) == nil)
check("v6 TCP checksum", (try? boundary.outboundIP(changed(f6,f6.count-1))) == nil)
check("IPv6 extension/fragment/ICMP unsupported", [0,44,58].allSatisfy { n in var a=f6; a[20]=UInt8(n); return (try? boundary.outboundIP(a)) == nil })
check("IPv4 fragment unsupported", { var a=f4; a[20]=0x20; a[24]=0x6e; return (try? boundary.outboundIP(a)) == nil }())
check("link group MAC invalid for configuration", FrameBoundary(hostMAC: [1,0,0,0,0,1], nextHopMAC:gateway,host4:hex("c0000201"),host6:Array(v6[8..<24]), remote4:expected4, remote6:expected6,mtu:1500) == nil)
check("same MAC invalid", FrameBoundary(hostMAC: host,nextHopMAC:host,host4:Array(v4[12..<16]),host6:Array(v6[8..<24]), remote4:expected4, remote6:expected6,mtu:1500) == nil)
check("no jumbo MTU", FrameBoundary(hostMAC:host,nextHopMAC:gateway,host4:Array(v4[12..<16]),host6:Array(v6[8..<24]), remote4:expected4, remote6:expected6,mtu:65535) == nil)
check("cross-family receipt refused", (try? boundary.returnFrame(r4, matching: flow6)) == nil)
check("same IP tuple on new session refused", {
    let newer=FrameBoundary(hostMAC:host,nextHopMAC:gateway,host4:Array(v4[12..<16]),host6:Array(v6[8..<24]), remote4:expected4, remote6:expected6,mtu:1500)!
    return (try? newer.returnFrame(r4, matching: flow4)) == nil
}())
check("same session, wrong flow with valid TCP checksum refused", {
    var sameSum=r6
    sameSum[41] -= 1; sameSum[43] += 1
    return (try? boundary.returnFrame(sameSum, matching: flow6)) == nil
}())
check("IPv4 legally omitted UDP checksum", {
    var a=f4; a[40]=0; a[41]=0; return (try? boundary.outboundIP(a)) != nil
}())
check("IPv6 UDP forbids zero checksum", {
    var a=f6; a[20]=17; a[58]=0; a[59]=25; a[60]=0; a[61]=0
    return (try? boundary.outboundIP(a)) == nil
}())
check("TCP header outside segment refused", {
    var a=f6; a[66]=0xf0; return (try? boundary.outboundIP(a)) == nil
}())
let v4TCP = hex("4500002d002a400040064e6ac0000201c6336402002a00630000000100000000500200407f06000068656c6c6f"), v4TCPReply = hex("4500002d002a400040064e6ac6336402c00002010063002a0000000100000000500200407f06000068656c6c6f")
check("v4TCP full bidirectional pairing", {
  let f=gateway+host+[8,0]+v4TCP
  guard let flow=try? boundary.openFlow(f) else { return false }
  return (try? boundary.returnFrame(v4TCPReply, matching:flow)) == host+gateway+[8,0]+v4TCPReply
}())
let v6UDP = hex("60000000000d114020010db800000000000000000000000120010db8000100000000000000000002002a0063000d5fff68656c6c6f"), v6UDPReply = hex("60000000000d114020010db800010000000000000000000220010db80000000000000000000000010063002a000d5fff68656c6c6f")
check("v6UDP full bidirectional pairing", {
  let f=gateway+host+[0x86,0xdd]+v6UDP
  guard let flow=try? boundary.openFlow(f) else { return false }
  return (try? boundary.returnFrame(v6UDPReply, matching:flow)) == host+gateway+[0x86,0xdd]+v6UDPReply
}())
let maxIP = hex("450005dc002a4000401148b0c0000201c6336402002a006305c8079a") + [UInt8](repeating: 0, count: 1472)
check("accept exact 1500-byte MTU", (try? boundary.outboundIP(gateway+host+[8,0]+maxIP)).map(Array.init) == maxIP)
check("valid TCP packet from an unlisted remote rejected", {
    var a=f6; a[52]=0; a[53]=4; a[70]=0x0f; a[71]=0xc6
    guard let other=FrameBoundary(hostMAC:host,nextHopMAC:gateway,host4:Array(v4[12..<16]),host6:Array(v6[8..<24]),remote4:expected4,remote6:Array(a[38..<54]),mtu:1500) else { return false }
    return (try? other.openFlow(a)) != nil && (try? boundary.openFlow(a)) == nil
}())
func changed(_ a:[UInt8],_ i:Int) -> [UInt8] { var b=a; b[i] ^= 1; return b }
print("PASS: \(checks) offline Ethernet boundary checks (no sockets or network changes)")
