// The helper only reads and discards these fixed OS inventories. No persisted identifiers or raw logs.
import Foundation
#if os(macOS)
import Darwin
#endif

enum NativeRouteInventory {
    static func routes(_ text: String, v6: Bool) throws -> [CoexistenceNetwork.Route] {
        var result = [CoexistenceNetwork.Route]()
        var columns: [String: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if fields.first == "Destination" {
                columns = [:]
                for (i, key) in fields.enumerated() { columns[key.lowercased()] = i }
                continue
            }
            guard !columns.isEmpty, !fields.isEmpty else { continue }
            guard let d = columns["destination"], let g = columns["gateway"], let f = columns["flags"],
                  let n = columns["netif"] ?? columns["iface"], max(d,g,f,n) < fields.count else { throw CoexistenceIssue.inventory }
            let dst = fields[d]
            let entry = RouteEntry(destination: dst, gateway: fields[g], flags: fields[f], interface: fields[n])
            let prefix: CIDR?
            if dst == "default" { prefix = CIDR(v6 ? "::/0" : "0.0.0.0/0") }
            else {
                guard !dst.isEmpty, !dst.hasPrefix("/"), !dst.hasPrefix("%"), dst.components(separatedBy: "/").count <= 2,
                      let length = dst.split(separator: "/", omittingEmptySubsequences: false).last,
                      !dst.contains("/") || !length.isEmpty && length.allSatisfy({ $0.isNumber }) else { throw CoexistenceIssue.inventory }
                prefix = entry.prefix
            }
            guard let prefix, prefix.isIPv6 == v6 else { throw CoexistenceIssue.inventory }
            result.append(.init(prefix: prefix, gateway: entry.gateway, iface: entry.interface, scoped: entry.isScoped,
                                unusable: entry.isReject || entry.flags.contains("B") || !entry.flags.contains("U"),
                                ephemeral: entry.flags.contains("W") || entry.flags.contains("L")))
        }
        guard columns["destination"] != nil && columns["gateway"] != nil && columns["flags"] != nil &&
                (columns["netif"] ?? columns["iface"]) != nil else { throw CoexistenceIssue.inventory }
        return result
    }

    static func resolvers(_ text: String) throws -> [CoexistenceNetwork.Resolver] {
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "No DNS configuration available" { return [] }
        var result = [CoexistenceNetwork.Resolver]()
        var group = CoexistenceNetwork.Resolver.Scope.global
        var rule: CoexistenceNetwork.Resolver?
        var seenHeader = false
        func finish() { if let r = rule { result.append(r) }; rule = nil }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DNS configuration") {
                finish(); seenHeader = true
                switch line {
                case "DNS configuration": group = .global
                case "DNS configuration (for scoped queries)": group = .scoped
                case "DNS configuration (for service-specific queries)": group = .service
                default: throw CoexistenceIssue.inventory
                }
            } else if line.hasPrefix("resolver #") {
                guard seenHeader else { throw CoexistenceIssue.inventory }
                finish(); rule = .init(scope: group)
            } else if rule != nil {
                guard let sep = line.firstIndex(of: ":") else { continue }
                let key = line[..<sep].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                if key == "domain" {
                    rule!.domain = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                } else if key.hasPrefix("search domain[") {
                    rule!.search.append(value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                } else if key.hasPrefix("nameserver[") {
                    guard !value.isEmpty, !value.contains("/"), !value.hasPrefix("%"),
                          CIDR.parse(value) != nil else { throw CoexistenceIssue.inventory }
                    rule!.servers.append(value)
                } else if key == "if_index" {
                    guard let left = value.firstIndex(of: "("), let right = value.firstIndex(of: ")"),
                          left < right, value.index(after: left) != right else { throw CoexistenceIssue.inventory }
                    rule!.iface = String(value[value.index(after:left)..<right])
                } else if key == "options" {
                    rule!.mdns = value.split(whereSeparator: \.isWhitespace).contains("mdns")
                } else if key == "port" {
                    guard let port = Int(value), (1...65535).contains(port) else { throw CoexistenceIssue.inventory }
                    rule!.port = port
                }
            }
        }
        finish()
        guard seenHeader else { throw CoexistenceIssue.inventory }
        return result
    }

    #if os(macOS)
    static func read(until deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(4))) throws -> CoexistenceNetwork {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { throw CoexistenceIssue.inventory }
        defer { freeifaddrs(first) }
        var types: [String: CoexistenceNetwork.Kind] = [:]
        var packets: [String: CoexistenceNetwork.Packets] = [:]
        var ordinary = CoexistenceNetwork.AddressEvidence()
        var complete = true
        for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let name = node.pointee.ifa_name else { complete = false; continue }
            let flags = Int32(bitPattern: node.pointee.ifa_flags)
            if flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
               let address = node.pointee.ifa_addr {
                let family = Int32(address.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0, let numeric = CIDR(String(cString: host)) {
                        ordinary.observe(numeric.bytes)
                    } else { complete = false }
                }
            }
            // Darwin getifaddrs exposes if_data only for the link-layer row.
            if flags & Int32(IFF_POINTOPOINT) != 0, node.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let raw = node.pointee.ifa_data {
                let data = raw.assumingMemoryBound(to: if_data.self).pointee
                let index = if_nametoindex(name)
                if index != 0 {
                    packets[String(cString: name)] = .init(index: index, sent: data.ifi_opackets, received: data.ifi_ipackets)
                }
            }
            types[String(cString: name)] = flags & Int32(IFF_LOOPBACK) != 0 ? .loopback :
                flags & Int32(IFF_POINTOPOINT) != 0 ? .pointToPoint : .ordinary
        }
        let v4 = try routes(run(.v4, until: deadline), v6: false), v6 = try routes(run(.v6, until: deadline), v6: true)
        return .init(interfaces: types, routes: v4 + v6, resolvers: try resolvers(run(.dns, until: deadline)),
                     packets: packets, ordinaryAddresses: complete ? ordinary : nil)
    }
    enum Query { case v4, v6, dns }
    // No shell, destinations, interface names, or caller-controlled arguments.
    private static func run(_ query: Query, until overall: ContinuousClock.Instant) throws -> String {
        guard ContinuousClock.now < overall else { throw CoexistenceIssue.inventory }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: query == .dns ? "/usr/sbin/scutil" : "/usr/sbin/netstat")
        p.arguments = query == .dns ? ["--dns"] : ["-r","-n","-W","-f",query == .v6 ? "inet6" : "inet"]
        p.environment = ["PATH":"/usr/bin:/bin:/usr/sbin:/sbin","LC_ALL":"C"]
        p.standardInput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardOutput = pipe
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        do { try p.run() } catch { throw CoexistenceIssue.inventory }
        pipe.fileHandleForWriting.closeFile()
        let fd = pipe.fileHandleForReading.fileDescriptor
        let deadline = min(overall, ContinuousClock.now.advanced(by: .seconds(2)))
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        defer { if p.isRunning { _ = Darwin.kill(p.processIdentifier, SIGKILL) } }
        while ContinuousClock.now < deadline {
            var pollfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pollfd, 1, 75)
            if ready == 0 || ready < 0 && errno == EINTR { continue }
            guard ready > 0 && pollfd.revents & Int16(POLLNVAL) == 0 else { throw CoexistenceIssue.inventory }
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0, data.count + n <= 4 << 20 else { throw CoexistenceIssue.inventory }
            if n == 0 {
                guard ended.wait(timeout: .now() + .milliseconds(200)) == .success, p.terminationStatus == 0,
                      let string = String(data: data, encoding: .utf8) else { throw CoexistenceIssue.inventory }
                return string
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        throw CoexistenceIssue.inventory
    }
    #endif
}

#if os(macOS)
extension NativeRouteCoexistence {
    struct ElectionFailure: Error { let reason: String }
    static func preflight(useCloudflareIPv6: Bool = false) throws -> Self {
        try Self(NativeRouteInventory.read(), useCloudflareIPv6: useCloudflareIPv6)
    }
    func validateInitialActivation(interface: String) throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var reason: String?
        do { try Self.waitForInitialElection(until: deadline, now: { .now },
            pause: { Thread.sleep(forTimeInterval: $0) }) {
            try validateAfterActivation(NativeRouteInventory.read(until: deadline), interface: interface, report: { reason = $0 })
        } } catch CoexistenceIssue.changed {
            throw ElectionFailure(reason: reason ?? CoexistenceIssue.changed.rawValue)
        } catch CoexistenceIssue.inventory where ContinuousClock.now >= deadline && reason != nil {
            throw ElectionFailure(reason: reason ?? CoexistenceIssue.changed.rawValue)
        }
    }
    func validateAfterActivation(interface: String) throws {
        try validateAfterActivation(NativeRouteInventory.read(), interface: interface)
    }
}
#endif
