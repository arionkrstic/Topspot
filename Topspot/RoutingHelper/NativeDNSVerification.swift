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
    static func addressQuery(id: UInt16) -> [UInt8] {
        Array(query(id: id).prefix(12)) + [7] + Array("example".utf8) + [3] + Array("org".utf8) + [0,0,1,0,1]
    }

    static func answersAddress(_ b: [UInt8], id: UInt16) -> Bool {
        validResponse(b, question: addressQuery(id: id), address: true)
    }

    static func answers(_ b: [UInt8], id: UInt16) -> Bool {
        validResponse(b, question: query(id: id), address: false)
    }

    private static func validResponse(_ b: [UInt8], question: [UInt8], address: Bool) -> Bool {
        guard b.count >= question.count, b.count <= 4096 else { return false }
        func word(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i+1]) }
        guard b.prefix(2).elementsEqual(question.prefix(2)), b[2] & 0xFA == 0x80, b[3] & 0x4F == 0,
              word(4) == 1, word(6) > 0, b[12..<question.count].elementsEqual(question.dropFirst(12)) else { return false }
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
        var cursor = question.count
        guard address || word(6) == 1 else { return false }
        for index in 0..<(word(6) + word(8) + word(10)) {
            let answer = index < word(6)
            guard let rr = endOfName(cursor, limit: b.count, rootOnly: answer && !address),
                  rr+10 <= b.count else { return false }
            let data = rr+10, limit = data+word(rr+8)
            guard limit <= b.count else { return false }
            if answer {
                guard word(rr+2) == 1 else { return false }
                if address {
                    // Only direct example.org IN A answers, never glue, aliases or sinkholes.
                    let owner = b[cursor..<rr]
                    guard owner.elementsEqual([0xC0,12]) || owner.elementsEqual(question[12..<(question.count-4)]),
                          word(rr) == 1, limit == data+4, publicAddress(b[data..<limit]) else { return false }
                } else {
                    guard word(rr) == 6, let server = endOfName(data, limit: limit),
                          let mailbox = endOfName(server, limit: limit), mailbox+20 == limit else { return false }
                }
            }
            cursor = limit
        }
        return cursor == b.count
    }

    private static func publicAddress(_ bytes: ArraySlice<UInt8>) -> Bool {
        let i = bytes.startIndex
        switch (bytes[i], bytes[i+1], bytes[i+2]) {
        case (0,_,_), (10,_,_), (100,64...127,_), (127,_,_), (169,254,_), (172,16...31,_),
             (192,0,0), (192,0,2), (192,88,99), (192,168,_), (198,18...19,_), (198,51,100),
             (203,0,113), (224...255,_,_): return false
        default: return true
        }
    }

    // Internal test seam for a socket owned by the fixture; shipping caller always uses port 53.
    static func exchange(server: String, port: UInt16, deadline: ContinuousClock.Instant) -> Bool {
        probe(server: server, port: port, deadline: deadline, retry: false)
    }

    static func verify(server: String, port: UInt16, deadline: ContinuousClock.Instant) -> Bool {
        probe(server: server, port: port, deadline: deadline, retry: true)
    }

    private static func probe(server: String, port: UInt16, deadline: ContinuousClock.Instant, retry: Bool) -> Bool {
        guard ContinuousClock.now < deadline, !server.utf8.contains(0) else { return false }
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
        // Alternate SOA and A through the final third of the budget. Keep both transactions
        // outstanding so a slow first reply still counts during the retry window.
        let id = UInt16.random(in: .min ... .max), addressID = id ^ 0x8000
        let attempts = retry ? 6 : 1
        var next = ContinuousClock.now, sent = 0
        let spacing = next.duration(to: deadline) / 6
        var buffer = [UInt8](repeating: 0, count: 4097)
        while ContinuousClock.now < deadline {
            if sent < attempts, ContinuousClock.now >= next {
                let bytes = sent.isMultiple(of: 2) ? query(id: id) : addressQuery(id: addressID)
                guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else { return false }
                sent += 1
                next = next.advanced(by: spacing)
            }
            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wake = sent < attempts ? min(next, deadline) : deadline
            let remaining = ContinuousClock.now.duration(to: wake)
            guard remaining > .zero else { continue }
            let milliseconds = min(remaining, .seconds(1)) / .milliseconds(1)
            let status = poll(&wait, 1, max(1, Int32(milliseconds.rounded(.up))))
            if status == 0 || status < 0 && errno == EINTR { continue }
            guard status > 0 && wait.revents & Int16(POLLIN) != 0 else { return false }
            let size = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
            guard size > 0, size <= 4096 else { return false }
            let reply = Array(buffer.prefix(size))
            if answers(reply, id: id) || (sent >= 2 && answersAddress(reply, id: addressID)) {
                return ContinuousClock.now < deadline
            }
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
        // A VPN forwarder can return SERVFAIL while its upstream path is being rebuilt.
        // Keep the ordinary relay budget unchanged and share one cap across VPN servers.
        let deadline = ContinuousClock.now.advanced(by: .seconds(preservingVPNDefaultDNS ? 6 : 3))
        let servers = dnsServers.prefix(3)
        for (index, server) in servers.enumerated() {
            let now = ContinuousClock.now
            guard now < deadline else { break }
            let until = now.advanced(by: now.duration(to: deadline) / (servers.count - index))
            if NativeDNSVerification.verify(server: server, port: 53, deadline: until) {
                try validateAfterActivation(interface: interface)
                return
            }
        }
        throw preservingVPNDefaultDNS ? CoexistenceIssue.vpnDNSResponse : CoexistenceIssue.dnsResponse
    }
}
#endif
