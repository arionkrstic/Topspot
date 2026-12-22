// Direct-build compatibility for a tunnel-only Mac. The interface carries no
// forwarded traffic. Never adopt a pre-existing link or sweep by name prefix.
import Foundation
struct VPNLinkIdentity {
    static let address = "10.83.0.1"
    enum Failure: Error { case unsafe }
    static func withLink(allowed: () -> Bool, execute: ([String]) throws -> String,
                         index: (String) -> UInt32, addresses: (String) -> [String]?, serve: () -> Void) throws {
        guard allowed() else { throw Failure.unsafe }
        let existing = Set(try execute(["-l"]).split(whereSeparator: \.isWhitespace).map(String.init))
        let name = try execute(["feth", "create"])
        guard let identity = Self(name: name, index: index(name), existing: existing) else { throw Failure.unsafe }
        do {
            guard addresses(name) == [], index(name) == identity.index else { throw Failure.unsafe }
            _ = try execute([name, "inet", address, "netmask", "255.255.255.255", "up"])
            guard let ips = addresses(name), identity.owns(index: index(name), addresses: ips) else { throw Failure.unsafe }
        } catch {
            if let ips = addresses(name), index(name) == identity.index, ips.isEmpty || ips == [address] {
                _ = try execute([name, "destroy"])
            }
            throw error
        }
        serve()
        guard let ips = addresses(name), identity.owns(index: index(name), addresses: ips) else { throw Failure.unsafe }
        _ = try execute([name, "destroy"])
    }
    let name: String, index: UInt32
    init?(name: String, index: UInt32, existing: Set<String>) {
        guard index != 0, !existing.contains(name), (5...15).contains(name.utf8.count),
              name.hasPrefix("feth"), name.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.name = name; self.index = index
    }
    func owns(index: UInt32, addresses: [String]) -> Bool {
        self.index == index && addresses == [Self.address]
    }
}

// Test the actual acknowledgement and EOF path with nonprivileged children.
final class VPNLinkPipe {
    private let control = Pipe()
    private let ended = DispatchSemaphore(value: 0)
    private var worker: Process?
    private var result: Bool?

    static func serve() {
        var byte: UInt8 = 1
        guard write(STDOUT_FILENO, &byte, 1) == 1 else { return }
        while read(STDIN_FILENO, &byte, 1) < 0 && errno == EINTR {}
    }
    func start(_ child: Process, milliseconds: Int32) throws -> Bool {
        guard worker == nil, result == nil else { return false }
        let ack = Pipe()
        child.standardInput = control; child.standardOutput = ack; child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [ended] _ in ended.signal() }
        try child.run(); worker = child
        let fd = ack.fileHandleForReading.fileDescriptor
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
        return poll(&event, 1, milliseconds) == 1 && read(fd, &byte, 1) == 1 && byte == 1 && child.isRunning
    }
    func stop() -> Bool {
        if let result { return result }
        try? control.fileHandleForWriting.close()
        let success = worker != nil && ended.wait(timeout: .now() + 1.5) == .success && worker?.terminationStatus == 0
        result = success
        return success
    }
}

#if os(macOS) && TOPSPOT_PASSTHROUGH_HELPER && TOPSPOT_EXPERIMENTAL_VPN_LINK
import Darwin

// A separate instance of the verified staged helper owns exactly one interface.
// Its only input is EOF. Closing the parent's pipe releases the lease even if
// the routing process crashes. The unprivileged forwarding child is unchanged.
final class VPNLinkLease {
    static let flag = "--topspot-overlay-link"
    private let worker = Process()
    private let pipe = VPNLinkPipe()
    private init() {}
    static func start() throws -> VPNLinkLease {
        let lease = VPNLinkLease()
        guard let helper = Bundle.main.executableURL, let id = Bundle.main.bundleIdentifier,
              id.hasSuffix(".routing") else { throw CoexistenceIssue.inventory }
        let executable = try BundledEngines.stagedEngine(helper, identifier: id)
        try BundledEngines.requireIntactCopy(executable)
        let child = lease.worker
        child.executableURL = executable; child.arguments = [flag]; child.environment = [:]
        guard try lease.pipe.start(child, milliseconds: 3000) else {
            _ = lease.stop(); throw CoexistenceIssue.inventory
        }
        return lease
    }
    var alive: Bool { worker.isRunning }
    func stop() -> Bool { pipe.stop() }
    private static func configure(_ arguments: [String]) throws -> String {
        let command = Process(), output = Pipe()
        command.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        command.arguments = arguments; command.environment = ["LC_ALL":"C", "PATH":"/usr/bin:/bin:/usr/sbin:/sbin"]
        command.standardInput = FileHandle.nullDevice; command.standardOutput = output; command.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in done.signal() }
        try command.run()
        guard done.wait(timeout: .now() + 1) == .success else {
            if command.isRunning { _ = Darwin.kill(command.processIdentifier, SIGKILL) }
            throw CoexistenceIssue.inventory
        }
        guard command.terminationStatus == 0 else { throw CoexistenceIssue.inventory }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func addresses(_ name: String) -> [String]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var result = [String]()
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let n = item.pointee.ifa_name, String(cString: n) == name,
                  let sa = item.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            result.append(String(cString: buf))
        }
        return result
    }
    static func run() throws {
        guard getuid() == 0, geteuid() == 0, let url = Bundle.main.executableURL,
              BundledEngines.isIntactCopy(url), getppid() > 1 else { throw CoexistenceIssue.inventory }
        signal(SIGPIPE, SIG_IGN)
        // EOF alone is authoritative, even if the parent exits before acknowledgement.
        // launchd may send SIGTERM to the group; do not skip the teardown on a signal.
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        try VPNLinkIdentity.withLink(allowed: {
            guard let fresh = try? NativeRouteInventory.read(until: .now.advanced(by: .seconds(1))) else { return false }
            return NativeRouteCoexistence.overlayForLink(in: fresh, excluding: nil) != nil
        }, execute: configure, index: { if_nametoindex($0) }, addresses: addresses, serve: {
            VPNLinkPipe.serve()
        })
    }
}
#endif