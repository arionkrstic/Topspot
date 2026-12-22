import Foundation
let new = VPNLinkIdentity(name: "feth12", index: 7, existing: ["en0", "feth9"])!
precondition(new.owns(index: 7, addresses: ["10.83.0.1"]))
precondition(!new.owns(index: 8, addresses: ["10.83.0.1"]))
precondition(!new.owns(index: 7, addresses: ["10.83.0.1", "192.0.2.1"]))
precondition(!new.owns(index: 7, addresses: []))
for name in ["feth", "feth9", "feth10 extra", "utun2", "feth-1", "feth١", "feth1000000000000"] {
    precondition(VPNLinkIdentity(name: name, index: 7, existing: ["feth9"]) == nil)
}
precondition(VPNLinkIdentity(name: "feth20", index: 0, existing: []) == nil)
print("PASS lease name, identity, address and reuse guards")
enum Fixture: Error { case interrupted }
for mode in ["normal", "address failed", "partial", "reuse", "extra", "lost", "collision", "blocked", "bad name", "destroy failed"] {
    var calls = [[String]](), index: UInt32 = 27, ips: [String]? = [], acknowledged = 0
    var failed = false
    do {
        try VPNLinkIdentity.withLink(allowed: { mode != "blocked" }, execute: { args in
            calls.append(args)
            switch args {
            case ["-l"]: return "en0 feth9 utun1"
            case ["feth", "create"]: return mode == "collision" ? "feth9" : mode == "bad name" ? "en0" : "feth1"
            case ["feth1", "inet", "10.83.0.1", "netmask", "255.255.255.255", "up"]:
                if mode == "address failed" { throw Fixture.interrupted }
                ips = ["10.83.0.1"]
                if mode == "partial" { throw Fixture.interrupted }
                return ""
            case ["feth1", "destroy"]:
                if mode == "destroy failed" { throw Fixture.interrupted }
                return ""
            default: fatalError("unexpected action")
            }
        }, index: { _ in index }, addresses: { _ in ips }, serve: {
            acknowledged += 1
            if mode == "reuse" { index += 1 }
            if mode == "extra" { ips?.append("192.0.2.1") }
            if mode == "lost" { ips = nil }
        })
    } catch { failed = true }
    precondition(acknowledged == (["normal","reuse","extra","lost","destroy failed"].contains(mode) ? 1 : 0), mode)
    precondition(calls.filter { $0.last == "destroy" }.count == (["normal","address failed","partial","destroy failed"].contains(mode) ? 1 : 0), mode)
    precondition(failed == (mode != "normal"), mode)
    if mode == "blocked" { precondition(calls.isEmpty) }
}
print("PASS lease lifecycle including partial setup, conflicting ownership and teardown failure")
