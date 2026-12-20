// Portable tests for the production activation transaction and HEV worker gate.
// Compile with -D TOPSPOT_ENGINE_FIXTURE and Topspot/RoutingHelper/Tunnel.swift. No system networking.
import Foundation
private enum FixtureFailure: Error { case injected }
@main enum TunnelEngineFixture {
    static func main() throws {
        let stages = ["acquire", "configure", "publish", "verify", "drop", "launch", "dns"]
        for failing in stages + ["none"] {
            var events: [String] = []
            func step(_ name: String) throws {
                events.append(name)
                if failing == name { throw FixtureFailure.injected }
            }
            do {
                let token = try TunnelActivation.start(acquire: { try step("acquire"); return 17 },
                    configure: { precondition($0 == 17); try step("configure") },
                    publish: { _ in try step("publish") }, verify: { _ in try step("verify") },
                    dropPrivileges: { try step("drop") }, launch: { _ in try step("launch") },
                    verifyResolver: { _ in try step("dns") }, discard: { value in
                        precondition(value == 17); events.append("release")
                    })
                precondition(failing == "none" && token == 17 && events == stages)
            } catch FixtureFailure.injected {
                let through = Array(stages.prefix(through: stages.firstIndex(of: failing)!))
                precondition(events == through + (failing == "acquire" ? [] : ["release"]))
            }
        }
        // Pre/post privilege-drop errors both release owned configd values; once
        // fd handoff starts, only process exit may close it under a live vendor thread.
        for handedOff in [false, true] {
            var ownership = TunnelDescriptorOwnership()
            if handedOff { ownership.handOff() }
            precondition(ownership.discard() == (handedOff ? .closeOnProcessExit : .closeNow))
            precondition(ownership.discard() == .alreadyDiscarded)
        }
        // Each exit race must fail setup or notify the active owner exactly once.
        let notScheduled = TunnelWorkerGate()
        do {
            try notScheduled.awaitStartup(scheduleBudget: .milliseconds(1)); preconditionFailure()
        } catch TunnelWorkerGate.Failure.notScheduled {}
        let earlyExit = TunnelWorkerGate()
        earlyExit.didEnter(); earlyExit.engineReturned { preconditionFailure() }
        do {
            try earlyExit.awaitStartup(scheduleBudget: .milliseconds(1), earlyExitGrace: .milliseconds(1))
            preconditionFailure()
        } catch TunnelWorkerGate.Failure.exited {}
        for _ in 0..<100 {
            let active = TunnelWorkerGate()
            let exit = DispatchSemaphore(value: 0), notified = DispatchSemaphore(value: 0)
            let worker = Thread {
                active.didEnter(); exit.wait()
                active.engineReturned { notified.signal() }
            }
            worker.start()
            try active.awaitStartup(scheduleBudget: .seconds(2), earlyExitGrace: .milliseconds(1))
            exit.signal()
            precondition(notified.wait(timeout: .now() + 2) == .success)
        }
        let search = ["tail.example", "lab.example"]
        let plan = try TunnelDNSPublication(servers: ["10.7.0.1"], search: search,
                                            scoped: ["lab.example": ["192.0.2.1"], "tail.example": ["192.0.2.2"]])
        precondition(plan.primary["SearchDomains"] as? [String] == search)
        precondition(plan.primary["SupplementalMatchDomains"] == nil)
        precondition(plan.supplemental.count == 2)
        precondition(plan.supplemental[0]["SupplementalMatchDomains"] as? [String] == ["lab.example"])
        precondition(plan.supplemental[0]["ServerAddresses"] as? [String] == ["192.0.2.1"])
        precondition(plan.supplemental[1]["SupplementalMatchDomainsNoSearch"] as? Int == 1)
        let noScopes = try TunnelDNSPublication(servers: ["10.7.0.1"], search: [], scoped: [:])
        precondition(noScopes.supplemental.isEmpty && noScopes.primary["SearchDomains"] == nil)
        for badScope in ["", ".", "broken..example"] {
            do {
                _ = try TunnelDNSPublication(servers: ["10.7.0.1"], search: [], scoped: [badScope: ["192.0.2.1"]])
                preconditionFailure()
            } catch TunnelDNSPublication.InvalidPlan.unsupported {}
        }
        print("2 descriptor lifecycles; 5 DNS publication cases; 8 engine transactions; 2 early failures; 100 active engine exits observed. No OS routes or packets.")
    }
}
