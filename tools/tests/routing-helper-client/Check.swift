import Foundation
@main struct Check {
    @MainActor static func main() async throws {
        let app = RoutingHelperClient()
        let svc = SMAppService.stub
        #if !TOPSPOT_NATIVE_ROUTING
        do { _ = try app.prepare(); fatalError("disabled build registered") } catch {}
        do { _ = try await app.begin(); fatalError("disabled build routed") } catch {}
        precondition(NSXPCConnection.latest == nil && svc.registrations == 0)
        print("PASS: candidate-disabled build cannot start or register.")
        #else
        RouteIdentity.permitsDirectRegistration = false
        do { _ = try app.prepare(); fatalError("sandboxed host registered") } catch {}
        do { try await app.remove(); fatalError("sandboxed host unregistered") } catch {}
        svc.status = .enabled
        do { _ = try await app.begin(); fatalError("sandboxed host opened XPC") } catch {}
        precondition(svc.registrations == 0 && svc.removals == 0 && NSXPCConnection.latest == nil)
        svc.status = .notRegistered
        RouteIdentity.permitsDirectRegistration = true
        let pending = try app.prepare()
        precondition(svc.registrations == 1 && pending == .awaitingApproval)
        do { _ = try await app.begin(); fatalError("unapproved begin") } catch {}
        precondition(NSXPCConnection.latest == nil)
        svc.status = .enabled
        let ready = try app.prepare()
        precondition(ready == .installed && svc.registrations == 1)
        let good = try await app.begin()
        precondition(good == "utun17" && app.activationServiceID == NSXPCConnection.latest?.id)
        try await app.pulse(); app.stop()
        precondition(svc.removals == 0 && NSXPCConnection.latest!.invalid)
        for m in ["badReceipt", "badInterface", "reject"] {
            NSXPCConnection.mode = m
            let previous = NSXPCConnection.starts
            do { _ = try await app.begin(); fatalError("bad begin") } catch {}
            precondition(NSXPCConnection.latest!.invalid)
            if m == "badReceipt" { precondition(NSXPCConnection.starts == previous && app.activationServiceID == nil) }
            else { precondition(app.activationServiceID == NSXPCConnection.latest?.id) }
        }
        NSXPCConnection.mode = "pause"
        let old = Task { @MainActor in try await app.begin() }
        while NSXPCConnection.latest?.saved == nil { await Task.yield() }
        let stale = NSXPCConnection.latest!
        app.stop()
        do { _ = try await old.value; fatalError("cancelled begin") } catch {}
        NSXPCConnection.mode = "normal"
        let again = try await app.begin()
        stale.saved?(true, "utun31")
        stale.invalidationHandler?()
        for _ in 0..<10 { await Task.yield() }
        precondition(again == "utun17" && NSXPCConnection.latest!.invalid == false)
        try await app.pulse()
        try await app.remove()
        precondition(svc.removals == 1 && svc.status == .notRegistered && NSXPCConnection.latest!.invalid)
        print("PASS: owner app prepare/begin incl. approval, identify+start, pulse, stop, stale cancellation, remove; all OS boundaries are doubles.")
        #endif
    }
}
