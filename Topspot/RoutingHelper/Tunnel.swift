// UTUN opening and service keys adapted from Passthrough TunnelEngine (Apache-2.0).
// One process owns exactly one interface. No inherited cleanup sweeps or command input.
import Foundation
import SystemConfiguration
import HevSocks5Tunnel

enum TrialTunnel {
    enum Failure: Error { case utun(String), setup }
    private static var store: SCDynamicStore?
    static func start() throws {
        guard geteuid() == 0, let nobody = getpwnam("nobody") else { throw Failure.setup }
        let uid = nobody.pointee.pw_uid, gid = nobody.pointee.pw_gid
        guard uid != 0, gid != 0 else { throw Failure.setup }
        let (fd, name) = try openUTun()
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, let plan = TunnelPlan(interface: name) else { throw Failure.setup }
        for step in plan.steps {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: step.path)
            process.environment = ["PATH":"/usr/bin:/bin:/usr/sbin:/sbin"]
            process.arguments = step.args
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure.setup }
        }
        guard let session = SCDynamicStoreCreate(nil, "Topspot trial" as CFString, nil, nil) else { throw Failure.setup }
        store = session
        let root = "State:/Network/Service/" + UUID().uuidString
        let entries: [(String,[String:Any])] = [
            ("/IPv4", ["Addresses":["10.7.0.2"], "DestAddresses":["10.7.0.1"], "Router":"10.7.0.1", "InterfaceName":name, "PrimaryRank":"First"]),
            ("/IPv6", ["Addresses":["fd00:7::2"], "PrefixLength":[128], "Router":"fd00:7::1", "InterfaceName":name, "PrimaryRank":"First"]),
            ("/DNS", ["ServerAddresses":["10.7.0.1"], "SupplementalMatchDomains":[""]]),
            ("", ["PrimaryRank":"First", "UserDefinedName":"Topspot trial"])]
        for (suffix, value) in entries {
            guard SCDynamicStoreAddTemporaryValue(session, (root + suffix) as CFString, value as CFDictionary) else { throw Failure.setup }
        }
        // No packet processing as root. Failure at any stage terminates this one-shot process.
        guard setgroups(0, nil) == 0, setgid(gid) == 0, setuid(uid) == 0,
              getuid() == uid, geteuid() == uid, getgid() == gid, getegid() == gid else { throw Failure.setup }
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
        let worker = Thread {
            _ = config.withUnsafeBufferPointer { hev_socks5_tunnel_main_from_str($0.baseAddress, UInt32($0.count), fd) }
            _exit(1)
        }
        worker.stackSize = 4 << 20
        worker.start()
    }
    private static func openUTun() throws -> (Int32, String) {
        let fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
        guard fd >= 0 else { throw Failure.utun(String(cString: strerror(errno))) }
        var info = ctl_info()
        withUnsafeMutablePointer(to: &info.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 96) { _ = strlcpy($0, "com.apple.net.utun_control", 96) }
        }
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
        return (fd, String(cString: nameBuffer))
    }
}
