// Offline Gate A only. No sockets, device APIs, raw descriptors, forwarding or shared state.
import Foundation

struct FrameBoundary {
    // Identity scopes synthetic flow receipts. It is not authentication.
    private let epoch = UUID()
    struct FlowReceipt: Equatable {
        fileprivate let epoch: UUID, six: Bool, proto: UInt8, remote: [UInt8]
        fileprivate let localPort: UInt16, remotePort: UInt16
    }
    enum Rejection: Error { case size, link, etherType, ip, fragment, checksum, transport, identity }
    let hostMAC: [UInt8], nextHopMAC: [UInt8], host4: [UInt8], host6: [UInt8], mtu: Int

    let remote4: [UInt8], remote6: [UInt8]
    init?(hostMAC: [UInt8], nextHopMAC: [UInt8], host4: [UInt8], host6: [UInt8], remote4: [UInt8], remote6: [UInt8], mtu: Int) {
        func unicast(_ v: [UInt8]) -> Bool {
            v.count == 6 && v[0] & 1 == 0 && v.contains(where: { $0 != 0 })
        }
        guard unicast(hostMAC), unicast(nextHopMAC), hostMAC != nextHopMAC,
              host4.count == 4, remote4.count == 4, host6.count == 16, remote6.count == 16,
              host4 != remote4, host6 != remote6, (1280...1500).contains(mtu) else { return nil }
        self.hostMAC = hostMAC; self.nextHopMAC = nextHopMAC
        self.remote4 = remote4; self.remote6 = remote6
        self.host4 = host4; self.host6 = host6; self.mtu = mtu
    }

    // Caller owns a bounded, materialized frame. No frame copy on the outbound path.
    func outboundIP(_ bytes: [UInt8]) throws -> ArraySlice<UInt8> {
        guard (14...mtu+14).contains(bytes.count) else { throw Rejection.size }
        guard bytes[0..<6].elementsEqual(nextHopMAC), bytes[6..<12].elementsEqual(hostMAC) else { throw Rejection.link }
        let kind = (Int(bytes[12]) << 8) | Int(bytes[13])
        guard kind == 0x0800 || kind == 0x86dd else { throw Rejection.etherType }
        let (range, is6) = try packet(bytes, at: 14, outbound: true)
        guard kind == (is6 ? 0x86dd : 0x0800) else { throw Rejection.etherType }
        // An interface may omit Ethernet minimum-size padding. If supplied, never expose
        // padding as IP data. A trailer/FCS/VLAN or an overlong payload is not supported.
        guard range.upperBound == bytes.count || bytes.count <= 60 else { throw Rejection.size }
        return bytes[range]
    }

    // A receipt can only be minted from a validated outbound frame. The boundary
    // owns no flow table; a real transport must limit and retire live receipts.
    func openFlow(_ frame: [UInt8]) throws -> FlowReceipt {
        let body = try outboundIP(frame)
        return receipt(frame, offset: body.startIndex, outbound: true)
    }

    private func receipt(_ bytes: [UInt8], offset o: Int, outbound: Bool) -> FlowReceipt {
        let six = bytes[o] >> 4 == 6, transport = o + (six ? 40 : 20)
        let addr = o + (six ? (outbound ? 24 : 8) : (outbound ? 16 : 12))
        let proto = bytes[o + (six ? 6 : 9)]
        func port(_ n: Int) -> UInt16 { UInt16(bytes[n]) << 8 | UInt16(bytes[n+1]) }
        return FlowReceipt(epoch: epoch, six: six, proto: proto,
                           remote: Array(bytes[addr..<addr+(six ? 16 : 4)]),
                           localPort: port(transport + (outbound ? 0 : 2)),
                           remotePort: port(transport + (outbound ? 2 : 0)))
    }

    func returnFrame(_ ip: [UInt8], matching flow: FlowReceipt) throws -> [UInt8] {
        guard !ip.isEmpty, ip.count <= mtu else { throw Rejection.size }
        let (range, is6) = try packet(ip, at: 0, outbound: false)
        guard range.count == ip.count else { throw Rejection.size }
        guard receipt(ip, offset: 0, outbound: false) == flow else { throw Rejection.identity }
        let kind: [UInt8] = is6 ? [0x86,0xdd] : [0x08,0x00]
        return hostMAC + nextHopMAC + kind + ip
    }

    private func packet(_ b: [UInt8], at o: Int, outbound: Bool) throws -> (Range<Int>, Bool) {
        guard b.count-o >= 20 else { throw Rejection.size }
        func word(_ i: Int) -> Int { (Int(b[i]) << 8) | Int(b[i+1]) }
        func words(_ r: Range<Int>) -> Int {
            var i = r.lowerBound, sum = 0
            while i+1 < r.upperBound { sum += word(i); i += 2 }
            if i < r.upperBound { sum += Int(b[i]) << 8 }
            return sum
        }
        func valid(_ s: Int) -> Bool {
            var v=s
            while v > 0xffff { v=(v & 0xffff) + (v >> 16) }
            return v == 0xffff
        }
        let six: Bool, proto: UInt8, end: Int, start: Int, addrSum: Int
        switch b[o] >> 4 {
        case 4:
            guard b[o] == 0x45, b[o+8] != 0 else { throw Rejection.ip }
            guard word(o+6) & 0xbfff == 0 else { throw Rejection.fragment } // reserved, MF, offset
            guard valid(words(o..<o+20)) else { throw Rejection.checksum }
            start=o+20; end=o+word(o+2); proto=b[o+9]; six=false
            let local = o+(outbound ? 12 : 16)
            guard b[local..<local+4].elementsEqual(host4) else { throw Rejection.identity }
            let other = o+(outbound ? 16 : 12)
            guard b[other..<other+4].elementsEqual(remote4) else { throw Rejection.identity }
            addrSum=words(o+12..<o+20)
        case 6:
            guard b.count-o >= 40, b[o+7] != 0 else { throw Rejection.ip }
            start=o+40; end=start+word(o+4); proto=b[o+6]; six=true
            let local = o+(outbound ? 8 : 24)
            guard b[local..<local+16].elementsEqual(host6) else { throw Rejection.identity }
            let other = o+(outbound ? 24 : 8)
            guard b[other..<other+16].elementsEqual(remote6) else { throw Rejection.identity }
            addrSum=words(o+8..<o+40)
        default: throw Rejection.ip
        }
        guard end >= start, end <= b.count, end-o <= mtu else { throw Rejection.size }
        let length = end-start
        switch proto {
        case 17:
            guard length >= 8, word(start+4) == length else { throw Rejection.transport }
            // IPv4 permits omitted UDP checksum. Refuse IPv6 zero checksum.
            if word(start+6) == 0 {
                guard !six else { throw Rejection.checksum }
                return (o..<end, six)
            }
        case 6:
            guard length >= 20 else { throw Rejection.transport }
            let hdr=Int(b[start+12] >> 4)*4
            guard hdr >= 20, hdr <= length else { throw Rejection.transport }
        default: throw Rejection.transport // also blocks all IPv6 extension headers/ICMP
        }
        guard valid(addrSum + Int(proto) + length + words(start..<end)) else { throw Rejection.checksum }
        return (o..<end,six)
    }
}
