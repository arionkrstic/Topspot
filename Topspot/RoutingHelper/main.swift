// The service has a single lifetime: one signed, foreground-console owner and
// one process-owned tunnel. Every exit releases the descriptor and configd session.
import Foundation
import Darwin

final class RouteService: NSObject, RouteIPC, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: "Topspot.routing.owner")
    private var owner: NSXPCConnection?
    private var ownerUID: uid_t = 0
    private var handshake = RoutingLaunchHandshake()
    private var lease = RoutingOwnerLease()
    private let origin = ContinuousClock.now
    private var now: TimeInterval {
        let d = origin.duration(to: .now).components
        return Double(d.seconds) + Double(d.attoseconds) * 1e-18
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "TopspotBase") as? String,
              Bundle.main.bundleIdentifier == base + ".routing",
              let requirement = RouteIdentity.requirement(for: base + ".mac"),
              c.effectiveUserIdentifier != 0, c.effectiveUserIdentifier == Self.consoleUID() else { return false }
        // The requirement is enforced by Foundation before each incoming message.
        do { try c.setCodeSigningRequirement(requirement) } catch { return false }
        guard queue.sync(execute: {
            guard owner == nil else { return false }
            owner = c; ownerUID = c.effectiveUserIdentifier; return true
        }) else { return false }
        c.exportedInterface = NSXPCInterface(with: RouteIPC.self)
        c.exportedObject = self
        c.interruptionHandler = { _exit(0) }
        c.invalidationHandler = { _exit(0) }
        c.resume()
        return true
    }
    private static func consoleUID() -> uid_t {
        var info = stat()
        return stat("/dev/console", &info) == 0 ? info.st_uid : 0
    }
    private func fail(_ detail: String, _ reply: @escaping (Bool, String) -> Void) {
        handshake.end(); lease.end()
        // Give XPC a brief chance to deliver the stage result; cleanup never
        // depends on the client receiving it. A failure is terminal for this PID.
        alarm(1)
        reply(false, detail)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { _exit(1) }
    }
    // No route mutation: hand the owner a random service identity *before*
    // begin, so it can observe exactly its own configd keys after a lost reply.
    func identifyNativeSession(_ reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard ownerUID != 0, ownerUID == Self.consoleUID(), handshake.identify() else {
                fail("Helper session unavailable.", reply); return
            }
            reply(true, TrialTunnel.serviceID.uuidString)
        }
    }
    func startNativeSession(_ reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard ownerUID != 0, ownerUID == Self.consoleUID(), handshake.claimStart() else {
                fail("Helper session unavailable.", reply); return
            }
            alarm(25)  // independent startup watchdog, including a blocked engine queue
            do {
                let iface = try TrialTunnel.start()
                guard ownerUID == Self.consoleUID(), lease.begin(at: now) else {
                    fail("Console session changed during setup.", reply); return
                }
                alarm(RoutingOwnerLease.timeout)
                reply(true, iface)
                tick()
            } catch {
                fail((error as? LocalizedError)?.errorDescription ?? "System networking setup failed.", reply)
            }
        }
    }
    private func tick() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            guard ownerUID == Self.consoleUID(), lease.alive(at: now) else { _exit(0) }
            tick()
        }
    }
    func renewNativeSession(_ reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard ownerUID == Self.consoleUID(), lease.alive(at: now) else {
                fail("The routing owner or its heartbeat expired.", reply); return
            }
            do { try TrialTunnel.checkCoexistence() }
            catch {
                fail((error as? LocalizedError)?.errorDescription ?? "The network configuration changed.", reply)
                return
            }
            guard lease.alive(at: now, renew: true) else {
                fail("The routing heartbeat expired.", reply); return
            }
            alarm(RoutingOwnerLease.timeout)
            reply(true, "")
        }
    }
    // XPC peer loss is also a stop request, even during blocked activation.
    func stopNativeSession() { _exit(0) }
}

#if TOPSPOT_NATIVE_ROUTING
guard getuid() == 0, let service = Bundle.main.bundleIdentifier, service.hasSuffix(".routing") else { exit(1) }
signal(SIGALRM, SIG_DFL)
var signals = sigset_t(); sigemptyset(&signals); sigaddset(&signals, SIGALRM)
pthread_sigmask(SIG_UNBLOCK, &signals, nil)
alarm(20)  // an unused Mach connection does not leave a privileged daemon behind
let delegate = RouteService()
let listener = NSXPCListener(machServiceName: service)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
#else
exit(1)
#endif
