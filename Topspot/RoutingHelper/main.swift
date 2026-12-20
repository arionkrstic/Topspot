import Foundation
import Darwin

// A single authenticated console app owns the trial. Termination releases both
// the sole utun FD and temporary configd keys, even on partial setup failures.
final class Trial: NSObject, RouteIPC, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "Topspot.trial")
    private var owner: NSXPCConnection?
    private var lease = RoutingLease()
    // ContinuousClock includes time spent asleep. A delayed wake cannot renew
    // an expired lease, even if no timer on the helper queue ran during sleep.
    private let origin = ContinuousClock.now
    private var now: TimeInterval {
        let d = origin.duration(to: .now).components
        return Double(d.seconds) + Double(d.attoseconds) * 1e-18
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "TopspotBase") as? String,
              let requirement = RouteIdentity.requirement(for: base + ".mac"),
              c.effectiveUserIdentifier != 0, c.effectiveUserIdentifier == getuidOfConsole() else { return false }
        do { try c.setCodeSigningRequirement(requirement) } catch { return false }
        guard queue.sync(execute: { if owner != nil { return false }; owner = c; return true }) else { return false }
        c.exportedInterface = NSXPCInterface(with: RouteIPC.self)
        c.exportedObject = self
        c.interruptionHandler = { _exit(0) }
        c.invalidationHandler = { _exit(0) }
        c.resume(); return true
    }
    private func getuidOfConsole() -> uid_t {
        var info = stat()
        return stat("/dev/console", &info) == 0 ? info.st_uid : 0
    }
    func begin(_ reply: @escaping (Bool) -> Void) {
        queue.async { [self] in
            guard lease.begin(at: now) else { _exit(1) }
            do { try TrialTunnel.start() } catch { _exit(1) }
            guard !lease.expired(at: now) else { _exit(1) }
            reply(true)
            tick()
        }
    }
    private func tick() {
        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
            if lease.expired(at: now) { _exit(0) }
            tick()
        }
    }
    func pulse(_ reply: @escaping (Bool) -> Void) {
        queue.async { [self] in
            guard lease.renew(at: now) else { _exit(0) }
            reply(true)
        }
    }
    func stop() { _exit(0) }
}

#if TOPSPOT_ROUTING_TRIAL
// Independent upper bound, including a blocked setup or dispatch queue.
signal(SIGALRM, SIG_DFL)
var signals = sigset_t(); sigemptyset(&signals); sigaddset(&signals, SIGALRM)
pthread_sigmask(SIG_UNBLOCK, &signals, nil)
alarm(RoutingLease.hardLimitSeconds)
DispatchQueue.global().asyncAfter(deadline: .now() + 12) { if geteuid() == 0 { _exit(1) } }
guard getuid() == 0, let service = Bundle.main.bundleIdentifier, service.hasSuffix(".routing") else { exit(1) }
let delegate = Trial()
let listener = NSXPCListener(machServiceName: service)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
#else
exit(1)
#endif
