// Verify a response, not the presence of a DNS preference. Only triggered when Connect
// starts routing, addressed to an already selected numeric resolver. No user hostname.
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum NativeDNSVerification {
    // The root SOA is small, public, stable to query, and never reveals a browsing name.
    static func query(id: UInt16) -> [UInt8] {
        [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 1]
    }
    static func answers(_ b: [UInt8], id: UInt16) -> Bool {
        guard b.count >= 17, b.count <= 4096 else { return false }
        func word(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i+1]) }
        guard word(0) == Int(id), b[2] & 0xFA == 0x80, b[3] & 0x0F == 0, word(4) == 1, word(6) > 0,
              b[12...16].elementsEqual([0,0,6,0,1]) else { return false }
        // Validate a compressed domain and return the byte after its wire encoding.
        // A compression pointer always points backwards to an earlier complete name.
        func endOfName(_ i: Int, limit: Int, rootOnly: Bool = false) -> Int? {
            var cursor = i, end: Int?, remaining = 255, bound = limit
            var visited: Set<Int> = []
            while cursor < bound, visited.insert(cursor).inserted, remaining >= 0 {
                let octet = Int(b[cursor])
                if octet == 0 { return end ?? (cursor+1) }
                if octet & 0xC0 == 0xC0 {
                    guard cursor+1 < bound else { return nil }
                    let target = ((octet & 63) << 8) | Int(b[cursor+1])
                    guard target >= 12 && target < cursor else { return nil }
                    if end == nil { end = cursor+2 }
                    bound = cursor; cursor = target
                } else {
                    guard !rootOnly, octet <= 63, cursor + 1 + octet < bound else { return nil }
                    cursor += 1 + octet; remaining -= octet + 1
                }
            }
            return nil
        }
        // The answer to ". SOA" is a root-owned SOA RR: two names followed by five 32-bit values.
        guard let rr = endOfName(17, limit: b.count, rootOnly: true), rr+10 <= b.count,
              word(rr) == 6, word(rr+2) == 1 else { return false }
        let limit = rr+10+word(rr+8)
        guard limit <= b.count, let server = endOfName(rr+10, limit: limit),
              let mailbox = endOfName(server, limit: limit), mailbox+20 == limit else { return false }
        return true
    }

    // Internal test seam for a socket owned by the fixture; shipping caller always uses port 53.
    static func exchange(server: String, port: UInt16, deadline: ContinuousClock.Instant) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_DGRAM
        #else
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_UDP)
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var ptr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(server, String(port), &hints, &ptr) == 0, let addr = ptr else { return false }
        defer { freeaddrinfo(addr) }
        let fd = socket(addr.pointee.ai_family, hints.ai_socktype, hints.ai_protocol)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) >= 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) >= 0,
              connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen) == 0 else { return false }
        let id = UInt16.random(in: .min ... .max), bytes = query(id: id)
        guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else { return false }
        var buffer = [UInt8](repeating: 0, count: 4097)
        while ContinuousClock.now < deadline {
            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let status = poll(&wait, 1, 75)
            if status == 0 || status < 0 && errno == EINTR { continue }
            guard status > 0 && wait.revents & Int16(POLLIN) != 0 else { return false }
            let size = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
            guard size > 0, size <= 4096 else { return false }
            if answers(Array(buffer.prefix(size)), id: id) { return true }
        }
        return false
    }
}
#if os(macOS)
extension NativeRouteCoexistence {
    func verifyResolverResponse(interface: String) throws {
        // Re-check that the kernel would send the DNS query over the selected route,
        // not over ordinary Wi-Fi. A successful reply alone would not establish this.
        try validateAfterActivation(interface: interface)
        // Bound total activation time; never use a public fallback when scoped DNS failed.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        for server in dnsServers.prefix(3) where ContinuousClock.now < deadline {
            let until = min(deadline, ContinuousClock.now.advanced(by: .seconds(1)))
            if NativeDNSVerification.exchange(server: server, port: 53, deadline: until) { return }
        }
        throw CoexistenceIssue.dnsResponse
    }
}
#endif
