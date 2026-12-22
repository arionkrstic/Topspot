// Topspot's narrow, signed XPC service. Passthrough originally owns one utun
// and an EngineChild; no unrelated VPN operations or startup sweeps are exposed.
import Foundation
import Darwin

#if TOPSPOT_NATIVE_ROUTING && TOPSPOT_PASSTHROUGH_HELPER
// The original child uses its inherited tun fd and ordinary outbound sockets;
// never give the forwarding process the routing daemon's root credentials.
private func prepareChildIdentity() -> Bool {
    if getuid() != 0 || geteuid() != 0 {
        return getuid() == geteuid() && getgid() == getegid() && getgid() != 0
    }
    guard let nobody = getpwnam("nobody") else { return false }
    let uid = nobody.pointee.pw_uid, gid = nobody.pointee.pw_gid
    return uid != 0 && gid != 0 && uid != uid_t.max && gid != gid_t.max
        && setgroups(0, nil) == 0 && setgid(gid) == 0 && setuid(uid) == 0
        && getuid() == uid && geteuid() == uid && getgid() == gid && getegid() == gid
}

final class RouteService: NSObject, RouteIPC, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: "Topspot.routing.owner")
    private var owner: NSXPCConnection?
    private var ownerUID: uid_t = 0
    private var handshake = RoutingLaunchHandshake()
    private var lease = RoutingOwnerLease()
    private let origin = ContinuousClock.now
    private let endLock = NSLock()
    private var ending = false
    private var retired: Bool { endLock.lock(); defer { endLock.unlock() }; return ending }
    private var now: TimeInterval {
        let d = origin.duration(to: .now).components
        return Double(d.seconds) + Double(d.attoseconds) * 1e-18
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "TopspotBase") as? String,
              Bundle.main.bundleIdentifier == base + ".routing",
              let requirement = RouteIdentity.requirement(for: base + ".mac"),
              c.effectiveUserIdentifier != 0, c.effectiveUserIdentifier == Self.consoleUID() else { return false }
        c.setCodeSigningRequirement(requirement)
        guard queue.sync(execute: {
            guard !retired, owner == nil else { return false }
            owner = c; ownerUID = c.effectiveUserIdentifier; return true
        }) else { return false }
        c.exportedInterface = NSXPCInterface(with: RouteIPC.self)
        c.exportedObject = self
        c.interruptionHandler = { [weak self] in self?.requestEnd() }
        c.invalidationHandler = { [weak self] in self?.requestEnd() }
        c.resume()
        return true
    }
    private static func consoleUID() -> uid_t {
        var info = stat()
        return stat("/dev/console", &info) == 0 ? info.st_uid : 0
    }
    // Retire exactly once. Queue teardown serially after any partial setup;
    // independently bound the wait even if an external OS command is stuck.
    // Forced death relies on the original child's parent pipe and fd lifetime,
    // not on process-name or route-prefix sweeps. Never assert restored here.
    func requestEnd() {
        endLock.lock()
        guard !ending else { endLock.unlock(); return }
        ending = true
        endLock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { _exit(1) }
        queue.async { [self] in
            handshake.end(); lease.end()
            PassthroughRouteEngineAdapter.stop()
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { _exit(0) }
        }
    }
    private func fail(_ detail: String, _ reply: @escaping (Bool, String) -> Void) {
        requestEnd()
        reply(false, detail)
    }
    func identifyPassthroughSessionV1(_ reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard !retired, ownerUID != 0, ownerUID == Self.consoleUID(), handshake.identify() else {
                fail("Helper session unavailable.", reply); return
            }
            reply(true, PassthroughRouteEngineAdapter.serviceID.uuidString)
        }
    }
    func startNativeSessionV2(_ useCloudflareIPv6: Bool, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard !retired, ownerUID != 0, ownerUID == Self.consoleUID(), handshake.claimStart() else {
                fail("Helper session unavailable.", reply); return
            }
            alarm(25)
            do {
                let iface = try PassthroughRouteEngineAdapter.start(useCloudflareIPv6: useCloudflareIPv6)
                guard !retired, ownerUID == Self.consoleUID(), lease.begin(at: now) else {
                    fail("Routing owner changed during setup.", reply); return
                }
                alarm(RoutingOwnerLease.timeout)
                reply(true, iface)
                tick()
            } catch {
                // A command-line error can contain device or network details.
                let detail = PassthroughRouteEngineAdapter.failureLabel(error)
                if let (name, index) = PassthroughRouteEngineAdapter.createdInterface, index != 0 {
                    fail("receipt|\(name)|\(index)|\(detail)", reply)
                } else { fail(detail, reply) }
            }
        }
    }
    private func tick() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            guard !retired, ownerUID == Self.consoleUID(), lease.alive(at: now) else { requestEnd(); return }
            tick()
        }
    }
    func renewNativeSession(_ reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard !retired, ownerUID == Self.consoleUID(), lease.alive(at: now) else {
                fail("The routing owner or its heartbeat expired.", reply); return
            }
            do { try PassthroughRouteEngineAdapter.checkCoexistence() }
            catch {
                fail(PassthroughRouteEngineAdapter.failureLabel(error), reply); return
            }
            guard !retired, lease.alive(at: now, renew: true) else {
                fail("The routing heartbeat expired.", reply); return
            }
            alarm(RoutingOwnerLease.timeout)
            reply(true, "")
        }
    }
    func stopNativeSession() { requestEnd() }
}
#endif

#if TOPSPOT_NATIVE_ROUTING && TOPSPOT_PASSTHROUGH_HELPER
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--topspot-engine-identity" {
    print(PassthroughRouteEngineAdapter.sourceMarker); exit(0)
}
#if TOPSPOT_EXPERIMENTAL_VPN_LINK
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == VPNLinkLease.flag {
    do { try VPNLinkLease.run(); exit(0) } catch { exit(1) }
}
#endif
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == EngineProcess.flag {
    guard prepareChildIdentity() else { exit(1) }
    EngineProcess.run()
}
guard CommandLine.arguments.count == 1, getuid() == 0, geteuid() == 0,
      let service = Bundle.main.bundleIdentifier, service.hasSuffix(".routing") else { exit(1) }
// Honor launchd termination and watchdogs on an independent queue, rather than
// defaulting to an immediate exit that skips orderly stop of the engine child.
let delegate = RouteService()
var sources: [DispatchSourceSignal] = []
for signo in [SIGTERM, SIGINT, SIGALRM] {
    signal(signo, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signo, queue: .global())
    source.setEventHandler { delegate.requestEnd() }
    source.resume()
    sources.append(source)
}
alarm(20)
let listener = NSXPCListener(machServiceName: service)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
#else
exit(1)
#endif
