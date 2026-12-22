// Direct-build compatibility for a tunnel-only Mac. The interface carries no
// forwarded traffic. Never adopt a pre-existing link or sweep by name prefix.
import Foundation
struct VPNLinkIdentity {
    static let address = "10.83.0.1"
    enum Failure: Error { case unsafe, commandUnconfirmed }
    struct Instance: Equatable {
        let index: UInt32, generation: UInt64
        // Darwin ifconfig -v reports the kernel's creation generation. A
        // missing/ambiguous field is not a license to fall back to name alone.
        init?(report: String, name: String) {
            let lines = report.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
            guard let header = lines.first, header.first == Substring(name + ":"),
                  header.count > 1, header[1].hasPrefix("flags="),
                  header.filter({ $0 == "index" }).count == 1, let i = header.firstIndex(of: "index"),
                  i+1 < header.count, let index = UInt32(header[i+1]), index > 0 else { return nil }
            let gens = lines.filter { $0.starts(with: ["generation","id:"]) }
            guard gens.count == 1, gens[0].count == 3, let generation = UInt64(gens[0][2]), generation > 0 else { return nil }
            self.index = index; self.generation = generation
        }
    }
    enum Addresses { case empty, marker, other }
    struct Snapshot {
        let instance: Instance, addresses: Addresses, up: Bool
        init?(report: String, name: String, tag: String) {
            guard let instance = Instance(report: report, name: name) else { return nil }
            let lines = report.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
            guard lines.filter({ $0.first == "ether" }) == [["ether",Substring(tag)]],
                  let open = lines[0][1].firstIndex(of: "<"), lines[0][1].last == ">" else { return nil }
            let flags = lines[0][1].suffix(from: lines[0][1].index(after: open))
            up = flags.dropLast().split(separator: ",").contains("UP")
            self.instance = instance
            let ips = lines.filter { $0.first == "inet" || $0.first == "inet6" }
            addresses = ips.isEmpty ? .empty : ips.count == 1 &&
                ips[0].starts(with: ["inet",Substring(VPNLinkIdentity.address),"netmask","0xffffffff"]) ? .marker : .other
        }
    }
    static func validClone(_ name: String) -> Bool {
        (5...15).contains(name.utf8.count) && name.hasPrefix("feth") &&
            name.utf8.dropFirst(4).allSatisfy { (48...57).contains($0) }
    }
    static func withLink(allowed: () -> Bool, execute: ([String]) throws -> String, serve: () -> Bool) throws {
        guard allowed() else { throw Failure.unsafe }
        let existing = Set(try execute(["-l"]).split(whereSeparator: \.isWhitespace).map(String.init))
        // A per-creation locally administered unicast address distinguishes
        // this clone before its first observation, even if an index is reused.
        let tag = ([UInt8(2)] + (0..<5).map { _ in UInt8.random(in: .min ... .max) })
            .map { String(format: "%02x", $0) }.joined(separator: ":")
        guard allowed() else { throw Failure.unsafe }
        let name = try execute(["feth", "create", "ether", tag])
        guard validClone(name), !existing.contains(name) else { throw Failure.unsafe }
        func inspect() throws -> Snapshot {
            let report = try execute(["-v", name])
            guard let snapshot = Snapshot(report: report, name: name, tag: tag) else { throw Failure.unsafe }
            return snapshot
        }
        // No rollback authority until we saw an empty, tagged new instance.
        // An unexpected observation is terminal: never retry it until it fits.
        let initial = try inspect()
        guard initial.addresses == .empty else { throw Failure.unsafe }
        func sameInstance() throws -> Snapshot {
            let current = try inspect()
            guard current.instance == initial.instance else { throw Failure.unsafe }
            return current
        }
        func check(_ allowedStates: [Addresses]) throws {
            guard try allowedStates.contains(sameInstance().addresses) else { throw Failure.unsafe }
        }
        func release(_ allowedStates: [Addresses]) throws {
            try check(allowedStates)
            _ = try execute([name, "destroy"])
        }
        guard allowed() else { try release([.empty]); throw Failure.unsafe }
        try check([.empty])
        do {
            _ = try execute([name, "inet", address, "netmask", "255.255.255.255", "up"])
        } catch Failure.commandUnconfirmed {
            throw Failure.commandUnconfirmed // never race a possibly still-running mutation
        } catch {
            try release([.empty, .marker]); throw error
        }
        let configured = try sameInstance()
        guard configured.addresses == .marker && configured.up else {
            // The command returned success without finishing setup. Only an
            // intact instance in a state our command could have left is ours.
            if configured.addresses != .other { try release([configured.addresses]) }
            throw Failure.unsafe
        }
        let orderlyEOF = serve()
        try release([.marker])
        guard orderlyEOF else { throw Failure.unsafe }
    }
}

// Test the actual acknowledgement and EOF path with nonprivileged children.
// All parent calls are serialized by the helper's routing owner.
final class VPNLinkPipe {
    private let control = Pipe(), ended = DispatchGroup()
    private var worker: Process?, closed = false

    static func parentWaiting() -> Bool {
        // Only an open, quiet pipe grants startup permission. EOF, control
        // data, interruption, or an invalid descriptor all decline mutation.
        var event = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 0) == 0
    }
    @discardableResult static func serve() -> Bool {
        var byte: UInt8 = 1
        var n: Int
        repeat { n = write(STDOUT_FILENO, &byte, 1) } while n < 0 && errno == EINTR
        guard n == 1 else { return false }
        repeat { n = read(STDIN_FILENO, &byte, 1) } while n < 0 && errno == EINTR
        return n == 0 // control bytes and read errors are not a clean shutdown
    }
    func start(_ child: Process, milliseconds: Int32) throws -> Bool {
        guard worker == nil, !closed, milliseconds > 0 else { return false }
        let ack = Pipe()
        // In particular the worker must not inherit a duplicate of its own
        // control writer; parent exit would then never produce EOF.
        for h in [control.fileHandleForWriting, control.fileHandleForReading,
                  ack.fileHandleForWriting, ack.fileHandleForReading] {
            let fd = h.fileDescriptor, flags = fcntl(fd, F_GETFD)
            guard flags >= 0 && fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        }
        child.standardInput = control; child.standardOutput = ack; child.standardError = FileHandle.nullDevice
        ended.enter()
        child.terminationHandler = { [ended] _ in ended.leave() }
        do { try child.run() } catch { ended.leave(); closeControl(); throw error }
        worker = child
        let fd = ack.fileHandleForReading.fileDescriptor
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(milliseconds) * 1_000_000
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            let remaining = Int32(clamping: (deadline - now + 999_999) / 1_000_000)
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
            let ready = poll(&event, 1, remaining)
            if ready < 0 && errno == EINTR { continue }
            guard ready == 1 && event.revents & Int16(POLLIN) != 0 else { break }
            let n = read(fd, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n == 1 && byte == 1 && child.isRunning { return true }
            break
        }
        closeControl()
        return false
    }
    private func closeControl() {
        if !closed { try? control.fileHandleForWriting.close(); closed = true }
    }
    func stop(timeout: DispatchTimeInterval = .milliseconds(1500)) -> Bool {
        closeControl()
        guard let worker, ended.wait(timeout: .now() + timeout) == .success else { return false }
        return worker.terminationReason == .exit && worker.terminationStatus == 0
    }
}

#if TOPSPOT_VPN_LINK_FIXTURE || (os(macOS) && TOPSPOT_PASSTHROUGH_HELPER && TOPSPOT_EXPERIMENTAL_VPN_LINK)
// Only the child-side fixed ifconfig wrapper calls this in the experimental
// build. Own the waitpid slot through termination: a Foundation Process can
// reap on a different thread, making isRunning + kill(pid) a racy pair.
enum VPNLinkCommand {
    static func capture(_ path: String, arguments: [String], milliseconds: Int = 1000) throws -> String {
        guard (1...5000).contains(milliseconds) else { throw VPNLinkIdentity.Failure.unsafe }
        // Ignoring SIGCHLD (or auto-reaping) relinquishes the wait slot on
        // exit. Refuse such hosts rather than signal a numeric PID afterwards.
        var disposition = sigaction()
        guard sigaction(SIGCHLD, nil, &disposition) == 0,
              disposition.sa_flags & SA_NOCLDWAIT == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        #if os(macOS)
        guard disposition.__sigaction_u.__sa_handler == nil else { throw VPNLinkIdentity.Failure.unsafe }
        #else
        guard disposition.__sigaction_handler.sa_handler == nil else { throw VPNLinkIdentity.Failure.unsafe }
        #endif
        var fds: [Int32] = [-1,-1]
        guard pipe(&fds) == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        defer { close(fds[0]); if fds[1] >= 0 { close(fds[1]) } }
        guard fds.allSatisfy({ $0 > 2 && fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }) else { throw VPNLinkIdentity.Failure.unsafe }
        #if os(macOS)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO) == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        let strings = [path] + arguments
        var argv = strings.map { strdup($0) } + [nil]
        let environment: [String] = ["LC_ALL=C", "PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        var envp = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid = pid_t(0), status: Int32 = -1
        guard !argv.dropLast().contains(where: { $0 == nil }), !envp.dropLast().contains(where: { $0 == nil }),
              posix_spawn(&pid, path, &actions, nil, &argv, &envp) == 0 else { throw VPNLinkIdentity.Failure.unsafe }
        close(fds[1]); fds[1] = -1
        func wait(_ options: Int32) -> pid_t {
            var result: pid_t
            repeat { result = waitpid(pid, &status, options) } while result < 0 && errno == EINTR
            return result
        }
        func abortOwned() throws -> Never {
            switch wait(WNOHANG) {
            case pid: throw VPNLinkIdentity.Failure.unsafe // already exited and reaped
            case 0:
                // No other waiter owns this child. If it exits here, it is a
                // zombie until we reap it, so the PID cannot name a new process.
                _ = kill(pid, SIGKILL)
                let until = ContinuousClock.now.advanced(by: .milliseconds(250))
                repeat {
                    let result = wait(WNOHANG)
                    if result == pid { throw VPNLinkIdentity.Failure.unsafe }
                    if result < 0 { throw VPNLinkIdentity.Failure.commandUnconfirmed }
                    Thread.sleep(forTimeInterval: 0.005)
                } while ContinuousClock.now < until
                let ownedPID = pid
                DispatchQueue.global().async {
                    var status: Int32 = 0
                    while waitpid(ownedPID, &status, 0) < 0 && errno == EINTR {}
                }
                throw VPNLinkIdentity.Failure.commandUnconfirmed
            default: throw VPNLinkIdentity.Failure.commandUnconfirmed // no proven wait slot; never signal
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
        var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while ContinuousClock.now < deadline {
            var event = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 25)
            if ready == 0 || ready < 0 && errno == EINTR { continue }
            guard ready == 1 else { try abortOwned() }
            let n = bytes.withUnsafeMutableBytes { read(fds[0], $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 && data.count + n <= 128 * 1024 else { try abortOwned() }
            if n == 0 {
                let result = wait(WNOHANG)
                if result == 0 { Thread.sleep(forTimeInterval: 0.005); continue }
                guard result == pid else { throw VPNLinkIdentity.Failure.commandUnconfirmed }
                guard status == 0, let text = String(data: data, encoding: .utf8) else { throw VPNLinkIdentity.Failure.unsafe }
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            data.append(contentsOf: bytes.prefix(n))
        }
        try abortOwned()
    }
}

#endif
#if os(macOS) && TOPSPOT_PASSTHROUGH_HELPER && TOPSPOT_EXPERIMENTAL_VPN_LINK
import Darwin
import Security

// A separate instance of the verified staged helper owns exactly one interface.
// Its only input is EOF. Closing the parent's pipe releases the lease even if
// the routing process crashes. The unprivileged forwarding child is unchanged.
final class VPNLinkLease {
    static let flag = "--topspot-overlay-link"
    private let worker = Process()
    private let pipe = VPNLinkPipe()
    private init() {}
    private var acknowledged = false
    static func start(overlay: CoexistenceNetwork.Route, index: UInt32) throws -> VPNLinkLease {
        guard validOverlayName(overlay.iface), index > 0,
              let instance = try generation(overlay.iface), instance.index == index else { throw CoexistenceIssue.inventory }
        let lease = VPNLinkLease()
        guard let helper = Bundle.main.executableURL, let id = Bundle.main.bundleIdentifier,
              id.hasSuffix(".routing") else { throw CoexistenceIssue.inventory }
        let executable = try BundledEngines.stagedEngine(helper, identifier: id)
        try BundledEngines.requireIntactCopy(executable)
        let child = lease.worker
        child.executableURL = executable; child.arguments = [flag]
        child.environment = ["TOPSPOT_LINK_OVERLAY":overlay.iface, "TOPSPOT_LINK_INDEX":String(index),
                             "TOPSPOT_LINK_GENERATION":String(instance.generation), "TOPSPOT_LINK_GATEWAY":overlay.gateway]
        lease.acknowledged = try lease.pipe.start(child, milliseconds: 5000)
        // A child that timed out may still be completing guarded cleanup.
        // Keep its handle with the owner, but never report that child as ready.
        return lease
    }
    private static func validOverlayName(_ name: String) -> Bool {
        (1...15).contains(name.utf8.count) && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }
    private static func generation(_ name: String) throws -> VPNLinkIdentity.Instance? {
        guard validOverlayName(name) else { return nil }
        return try .init(report: configure(["-v", name]), name: name)
    }
    var alive: Bool { acknowledged && worker.isRunning }
    func stop() -> Bool { pipe.stop() }
    private static func configure(_ arguments: [String]) throws -> String {
        try VPNLinkCommand.capture("/sbin/ifconfig", arguments: arguments)
    }
    private static func verifiedParent(_ pid: pid_t) -> Bool {
        guard pid > 1, let id = Bundle.main.bundleIdentifier, id.hasSuffix(".routing"),
              let rule = RouteIdentity.requirement(for: id) else { return false }
        var parent: SecCode?, requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &parent) == errSecSuccess, let parent,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(parent, [], requirement) == errSecSuccess else { return false }
        return getppid() == pid // never adopt reparenting
    }
    static func run() throws {
        let pid = getppid()
        var control = stat(), output = stat()
        guard getuid() == 0, geteuid() == 0, let url = Bundle.main.executableURL,
              BundledEngines.isIntactCopy(url), verifiedParent(pid),
              fstat(STDIN_FILENO, &control) == 0, control.st_mode & S_IFMT == S_IFIFO,
              fstat(STDOUT_FILENO, &output) == 0, output.st_mode & S_IFMT == S_IFIFO else { throw CoexistenceIssue.inventory }
        let env = ProcessInfo.processInfo.environment
        guard let name = env["TOPSPOT_LINK_OVERLAY"], validOverlayName(name),
              let index = env["TOPSPOT_LINK_INDEX"].flatMap(UInt32.init), index > 0,
              let birth = env["TOPSPOT_LINK_GENERATION"].flatMap(UInt64.init), birth > 0,
              let gateway = env["TOPSPOT_LINK_GATEWAY"] else { throw CoexistenceIssue.inventory }
        signal(SIGPIPE, SIG_IGN)
        // EOF alone is authoritative, even if the parent exits before acknowledgement.
        // launchd may send SIGTERM to the group; do not skip the teardown on a signal.
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        try VPNLinkIdentity.withLink(allowed: {
            guard let fresh = try? NativeRouteInventory.read(until: .now.advanced(by: .seconds(1))),
                  let route = NativeRouteCoexistence.overlayForLink(in: fresh, excluding: nil),
                  route.iface == name, route.gateway == gateway, fresh.packets[name]?.index == index,
                  let instance = try? generation(name) else { return false }
            return instance.index == index && instance.generation == birth && getppid() == pid && VPNLinkPipe.parentWaiting()
        }, execute: configure, serve: VPNLinkPipe.serve)
    }
}
#endif