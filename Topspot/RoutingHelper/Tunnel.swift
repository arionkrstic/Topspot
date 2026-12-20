// UTUN opening/service publication and HEV startup grace adapted from Passthrough
// macOS/Helper/TunnelEngine.swift (Apache-2.0). One authenticated helper process
// owns one route activation; never sweep other services or execute client input.
import Foundation

/// The same transaction is exercised by the hardware-free failure fixtures and the helper.
/// Acquisition must return the resources it owns or clean up before throwing. After
/// acquisition every failure releases the private resources, including partial setup.
enum TunnelActivation {
    static func start<R>(acquire: () throws -> R, configure: (R) throws -> Void,
                         publish: (R) throws -> Void, verify: (R) throws -> Void,
                         dropPrivileges: () throws -> Void, launch: (R) throws -> Void,
                         verifyResolver: (R) throws -> Void, discard: (R) -> Void) throws -> R {
        let resources = try acquire()
        do {
            try configure(resources)
            try publish(resources)
            try verify(resources)
            try dropPrivileges()
            try launch(resources)
            try verifyResolver(resources)
            return resources
        } catch {
            discard(resources)
            throw error
        }
    }
}

/// Closing the tunnel fd on one thread while HEV may use it on another risks
/// the fd number being reused. Before handoff we close it ourselves; after
/// handoff only ending the one-shot helper process owns that teardown.
struct TunnelDescriptorOwnership {
    enum Disposition: Equatable { case closeNow, closeOnProcessExit, alreadyDiscarded }
    private var handedOff = false, discarded = false
    mutating func handOff() { precondition(!handedOff && !discarded); handedOff = true }
    mutating func discard() -> Disposition {
        if discarded { return .alreadyDiscarded }
        discarded = true
        return handedOff ? .closeOnProcessExit : .closeNow
    }
}

/// HEV has no readiness callback. Catch an immediately failing engine rather than
/// answering begin() just because Thread.start() returned. Actual forwarding is
/// separately verified by the client; a quiet thread is not evidence of Internet.
final class TunnelWorkerGate: @unchecked Sendable {
    enum Failure: LocalizedError {
        case notScheduled, exited
        var errorDescription: String? {
            switch self {
            case .notScheduled: return "The forwarding engine did not start in time."
            case .exited: return "The forwarding engine exited during startup."
            }
        }
    }
    private let entered = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var didExit = false, accepted = false
    func didEnter() { entered.signal() }

    /// Once accepted, any return from the long-running vendor call is terminal.
    func engineReturned(onActiveExit: () -> Void) {
        lock.lock(); didExit = true; let wasActive = accepted; lock.unlock()
        finished.signal()
        if wasActive { onActiveExit() }
    }

    func awaitStartup(scheduleBudget: DispatchTimeInterval = .seconds(2),
                      earlyExitGrace: DispatchTimeInterval = .milliseconds(600)) throws {
        guard entered.wait(timeout: .now() + scheduleBudget) == .success else { throw Failure.notScheduled }
        guard finished.wait(timeout: .now() + earlyExitGrace) == .timedOut else { throw Failure.exited }
        lock.lock(); defer { lock.unlock() }
        guard !didExit else { throw Failure.exited }
        accepted = true
    }
}

/// Search order matters for unqualified names. Keep original search suffixes on
/// the primary resolver, never create an empty catch-all supplemental rule, and
/// never alter another service's entries. The inventory owns policy/election.
struct TunnelDNSPublication {
    let primary: [String:Any]
    let supplemental: [[String:Any]]
    init(servers: [String], search: [String], scoped: [String:[String]]) throws {
        func validSuffix(_ s: String) -> Bool {
            guard !s.isEmpty, s.utf8.count <= 253 else { return false }
            let labels = s.split(separator: ".", omittingEmptySubsequences: false)
            return labels.allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) ||
                    (48...57).contains($0) || $0 == 45 || $0 == 95
                }
            }
        }
        guard !servers.isEmpty, search.count <= 64, scoped.count <= 64,
              search.allSatisfy(validSuffix), scoped.allSatisfy({ validSuffix($0.key) && !$0.value.isEmpty })
        else { throw InvalidPlan.unsupported }
        var first: [String:Any] = ["ServerAddresses": servers]
        if !search.isEmpty { first["SearchDomains"] = search }
        primary = first
        supplemental = scoped.sorted { $0.key < $1.key }.map { domain, addresses in
            ["ServerAddresses": addresses, "SupplementalMatchDomains": [domain],
             "SupplementalMatchDomainsNoSearch": 1] as [String:Any]
        }
    }
    enum InvalidPlan: LocalizedError {
        case unsupported
        var errorDescription: String? { "Could not preserve the existing DNS search domains." }
    }
}

#if os(macOS) && !TOPSPOT_ENGINE_FIXTURE
import Darwin
import SystemConfiguration
import HevSocks5Tunnel

enum TrialTunnel {
    enum Failure: LocalizedError {
        case utun(String), invalidInterface, identity, alreadyActive, addressSetup, routeSetup
        case commandTimeout, serviceStore, servicePublication, dropPrivileges, notRunning
        var errorDescription: String? {
            switch self {
            case .utun(let reason): return "Could not open the virtual network interface (\(reason))."
            case .invalidInterface: return "macOS did not provide a usable virtual interface."
            case .identity: return "The authorized routing helper could not acquire its operating identity."
            case .alreadyActive: return "A routing session already owns this helper."
            case .addressSetup: return "macOS did not configure the virtual interface addresses."
            case .routeSetup: return "macOS did not install the requested interface routes."
            case .commandTimeout: return "macOS did not finish configuring the virtual interface in time."
            case .serviceStore: return "Could not open a temporary macOS network service."
            case .servicePublication: return "Could not publish this session's temporary network settings."
            case .dropPrivileges: return "Could not drop privileges before starting the forwarding engine."
            case .notRunning: return "No forwarding session is active."
            }
        }
    }
    /// Accessed only by the authenticated helper's serial owner queue.
    static let serviceID = UUID()
    private static var active: Session?

    private final class Session {
        let fd: Int32, name: String, snapshot: NativeRouteCoexistence
        var store: SCDynamicStore?
        var descriptorOwnership = TunnelDescriptorOwnership()
        init(fd: Int32, name: String, snapshot: NativeRouteCoexistence) {
            self.fd = fd; self.name = name; self.snapshot = snapshot
        }
        func discard() {
            // Unique keys use AddTemporaryValue only. Closing this connection
            // retracts exactly those keys, even for a partially published service.
            store = nil
            // Never close/reuse a descriptor concurrently with HEV. Once a thread
            // has been handed the fd the one-shot helper MUST exit on every stop
            // or failed start. Kernel teardown owns the descriptor in that case.
            if descriptorOwnership.discard() == .closeNow { Darwin.close(fd) }
        }
        deinit { discard() }
    }

    @discardableResult static func start() throws -> String {
        guard active == nil else { throw Failure.alreadyActive }
        guard getuid() == 0, geteuid() == 0, let nobody = getpwnam("nobody") else { throw Failure.identity }
        let uid = nobody.pointee.pw_uid, gid = nobody.pointee.pw_gid
        guard uid != 0, gid != 0 else { throw Failure.identity }
        let session = try TunnelActivation.start(acquire: {
            let snapshot = try NativeRouteCoexistence.preflight()
            let (fd, name) = try openUTun()
            return Session(fd: fd, name: name, snapshot: snapshot)
        }, configure: { session in
            guard fcntl(session.fd, F_SETFD, FD_CLOEXEC) == 0, let plan = TunnelPlan(interface: session.name)
            else { throw Failure.invalidInterface }
            for step in plan.steps { try apply(path: step.path, args: step.args) }
        }, publish: publish, verify: { session in
            try session.snapshot.validateInitialActivation(interface: session.name)
        }, dropPrivileges: {
            guard setgroups(0, nil) == 0, setgid(gid) == 0, setuid(uid) == 0,
                  getuid() == uid, geteuid() == uid, getgid() == gid, getegid() == gid
            else { throw Failure.dropPrivileges }
        }, launch: launch, verifyResolver: { session in
            try session.snapshot.verifyResolverResponse(interface: session.name)
        }, discard: { $0.discard() })
        active = session
        return session.name
    }

    static func checkCoexistence() throws {
        guard let active else { throw Failure.notRunning }
        try active.snapshot.validateAfterActivation(interface: active.name)
    }

    private static func publish(_ s: Session) throws {
        guard let store = SCDynamicStoreCreate(nil, "Topspot routing" as CFString, nil, nil) else { throw Failure.serviceStore }
        s.store = store
        let root = "State:/Network/Service/" + serviceID.uuidString
        let rank = s.snapshot.primaryRank
        let dns = try TunnelDNSPublication(servers: s.snapshot.dnsServers, search: s.snapshot.dnsSearchDomains,
                                           scoped: s.snapshot.supplementalDNS)
        let entries: [(String, [String:Any])] = [
            ("/IPv4", ["Addresses":["10.7.0.2"], "DestAddresses":["10.7.0.1"], "Router":"10.7.0.1", "InterfaceName":s.name, "PrimaryRank":rank]),
            ("/IPv6", ["Addresses":["fd00:7::2"], "PrefixLength":[128], "Router":"fd00:7::1", "InterfaceName":s.name, "PrimaryRank":rank]),
            ("/DNS", dns.primary),
            ("", ["PrimaryRank":rank, "UserDefinedName":"Topspot"])]
        // Install protected suffixes before advertising the new default resolver.
        // All keys belong to this retained configd session; no permanent SetValue.
        let scoped = dns.supplemental.enumerated().map { (root + "-dns-\($0.offset)/DNS", $0.element) }
        for (key, value) in scoped + entries.map({ (root + $0.0, $0.1) }) {
            guard SCDynamicStoreAddTemporaryValue(store, key as CFString, value as CFDictionary) else {
                throw Failure.servicePublication
            }
        }
    }

    // Fixed absolute paths and arguments from an in-process TunnelPlan only.
    // Spawn with a clean environment; reject inherited descriptors. No child
    // inherits the utun; wait for exactly this child (no kill-by-name or sweep).
    private static func apply(path: String, args: [String]) throws {
        let failure: Failure = path == "/sbin/ifconfig" ? .addressSetup : .routeSetup
        guard path == "/sbin/ifconfig" || path == "/sbin/route" else { throw failure }
        // Leave the child no inherited, closed, or accidentally reused stdio slot.
        // In particular, routing sockets it opens must never become stdout/stderr.
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (fd, mode) in [(STDIN_FILENO, O_RDONLY), (STDOUT_FILENO, O_WRONLY), (STDERR_FILENO, O_WRONLY)] {
            guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", mode, 0) == 0 else { throw failure }
        }
        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { throw failure }
        let argv = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard !argv.dropLast().contains(where: { $0 == nil }) else { throw failure }
        let env: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attrs, argv, env) == 0 else { throw failure }
        var status: Int32 = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid {
                guard status == 0 else { throw failure }; return
            }
            if r < 0 && errno != EINTR { throw failure }
            if ContinuousClock.now >= deadline {
                // No other code reaps this pid. It cannot be reused until our wait.
                _ = Darwin.kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                throw Failure.commandTimeout
            }
            usleep(10_000)
        }
    }

    private static func launch(_ session: Session) throws {
        let config = Array("""
        tunnel:
          mtu: 1500
          ipv4: 10.7.0.2
          ipv6: 'fd00:7::2'
        socks5:
          address: 127.0.0.1
          port: 17890
          udp: 'tcp'
        misc:
          log-level: error
          connect-timeout: 8000

        """.utf8)
        let gate = TunnelWorkerGate()
        let fd = session.fd
        let worker = Thread {
            gate.didEnter()
            _ = config.withUnsafeBufferPointer { hev_socks5_tunnel_main_from_str($0.baseAddress, UInt32($0.count), fd) }
            gate.engineReturned { _exit(1) }
        }
        worker.name = "Topspot forwarding"
        worker.stackSize = 4 << 20
        session.descriptorOwnership.handOff()
        worker.start()
        try gate.awaitStartup()
    }
    private static func openUTun() throws -> (Int32, String) {
        let fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
        guard fd >= 0 else { throw Failure.utun(String(cString: strerror(errno))) }
        var info = ctl_info()
        let capacity = MemoryLayout.size(ofValue: info.ctl_name)
        guard capacity > 0, MemoryLayout<ctl_info>.size == 100,
              withUnsafeMutablePointer(to: &info.ctl_name, {
                  $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                      strlcpy($0, "com.apple.net.utun_control", capacity)
                  }
              }) < capacity else { close(fd); throw Failure.invalidInterface }
        // CTLIOCGINFO = _IOWR('N', 3, struct ctl_info); above guards its encoded size.
        let CTLIOCGINFO: UInt = 0xC0644E03
        guard ioctl(fd, CTLIOCGINFO, &info) == 0 else {
            let why = String(cString: strerror(errno)); close(fd); throw Failure.utun("ioctl: \(why)")
        }
        var addr = sockaddr_ctl()
        addr.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
        addr.sc_family = UInt8(AF_SYSTEM)
        addr.ss_sysaddr = UInt16(AF_SYS_CONTROL)
        addr.sc_id = info.ctl_id
        addr.sc_unit = 0 // let the kernel pick the next free utunN
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size)) }
        }
        guard connected == 0 else {
            let why = String(cString: strerror(errno)); close(fd); throw Failure.utun("connect: \(why)")
        }
        var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        var length = socklen_t(nameBuffer.count)
        guard getsockopt(fd, SYSPROTO_CONTROL, 2 /* UTUN_OPT_IFNAME */, &nameBuffer, &length) == 0 else {
            let why = String(cString: strerror(errno)); close(fd); throw Failure.utun("ifname: \(why)")
        }
        guard Int(length) <= nameBuffer.count, let end = nameBuffer.firstIndex(of: 0),
              end > 0, let name = String(bytes: nameBuffer[..<end].map { UInt8(bitPattern: $0) }, encoding: .ascii) else {
            close(fd); throw Failure.invalidInterface
        }
        return (fd, name)
    }
}
#endif
