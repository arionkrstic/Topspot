import Foundation

// Replays of fixed-system-command results only. No network APIs, utilities,
// services or interfaces are used by this executable.
enum Fixture: Error { case interrupted }
let marker = VPNLinkIdentity.address
struct Link {
    var index = 27, generation = 530
    var name = "feth1", tag = "", addresses = [String](), up = false
    var report: String {
        let flags = up ? "UP,RUNNING" : "BROADCAST"
        return (["\(name): flags=1<\(flags)> mtu 1500 index \(index)", "\tether \(tag)", "\tgeneration id: \(generation)"] + addresses).joined(separator: "\n")
    }
}
let expected = "inet \(marker) netmask 0xffffffff"
for name in ["feth", "feth10 extra", "utun2", "feth-1", "feth١", "feth1000000000000"] {
    precondition(!VPNLinkIdentity.validClone(name))
}
var sample = Link(); sample.tag = "02:20:30:43:55:23"
for text in [sample.report.replacingOccurrences(of: "generation id: 530", with: ""),
             sample.report.replacingOccurrences(of: "generation id: 530", with: "generation id: 0"),
             sample.report + "\ngeneration id: 531", sample.report.replacingOccurrences(of:"index 27", with:"index 0"),
             sample.report.replacingOccurrences(of:"feth1:", with:"feth2:"), sample.report + "\nether \(sample.tag)"] {
    precondition(VPNLinkIdentity.Snapshot(report: text, name: "feth1", tag: sample.tag) == nil)
}
print("PASS strict name, tagged address, index and kernel creation-generation parsing")
let served = ["normal", "reuse", "same index new generation", "different tag", "extra v4", "extra v6", "mask changed", "lost", "unexpected control", "destroy failed"]
let destroys = ["normal","address failed","partial","destroy failed","overlay changed after create","unexpected control","configured but down","configuration did nothing"]
let modes = served + ["address failed", "partial", "uncertain command", "collision", "blocked", "overlay changed before create",
                       "overlay changed after create", "bad name", "preconfigured marker", "preconfigured v6", "already replaced",
                       "changed during setup", "partial conflict", "configured but down","configuration did nothing"]
for mode in modes {
    var calls = [[String]](), link = Link(), approvals = 0, acknowledged = 0, failed = false, lost = false
    do {
        try VPNLinkIdentity.withLink(allowed: {
            approvals += 1
            return mode != "blocked" && !(mode == "overlay changed before create" && approvals == 2) &&
                !(mode == "overlay changed after create" && approvals == 3)
        }, execute: { args in
            calls.append(args)
            if args == ["-l"] { return "en0 feth9 utun1" }
            if args.count == 4 && args.prefix(3).elementsEqual(["feth","create","ether"]) {
                link.tag = args[3]
                if mode == "collision" { return "feth9" }
                if mode == "bad name" { return "en0" }
                if mode == "preconfigured marker" { link.addresses = [expected] }
                if mode == "preconfigured v6" { link.addresses = ["inet6 fe80::32 prefixlen 64"] }
                if mode == "already replaced" { link.tag = "unrelated" }
                return "feth1"
            }
            switch args {
            case ["-v", "feth1"]:
                if lost { throw Fixture.interrupted }
                return link.report
            case ["feth1", "inet", marker, "netmask", "255.255.255.255", "up"]:
                if mode == "address failed" { throw Fixture.interrupted }
                if mode == "uncertain command" { throw VPNLinkIdentity.Failure.commandUnconfirmed }
                link.addresses = [expected]; link.up = mode != "configured but down"
                if mode == "configuration did nothing" { link.addresses = [] }
                if mode == "partial" { throw Fixture.interrupted }
                if mode == "partial conflict" { link.addresses += ["inet6 fd00::17 prefixlen 64"]; throw Fixture.interrupted }
                if mode == "changed during setup" { link.generation += 1 }
                return ""
            case ["feth1", "destroy"]:
                if mode == "destroy failed" { throw Fixture.interrupted }
                return ""
            default: fatalError("unexpected action")
            }
        }, serve: {
            acknowledged += 1
            if mode == "reuse" { link.index += 1 }
            if mode == "same index new generation" { link.generation += 1 }
            if mode == "different tag" { link.tag = "unrelated" }
            if mode == "extra v4" { link.addresses.append("inet 192.0.2.2 netmask 0xffffffff") }
            if mode == "extra v6" { link.addresses.append("inet6 fd00::27 prefixlen 64") }
            if mode == "mask changed" { link.addresses = ["inet \(marker) netmask 0xffffff00"] }
            if mode == "lost" { lost = true }
            return mode != "unexpected control"
        })
    } catch { failed = true }
    precondition(acknowledged == (served.contains(mode) ? 1 : 0), mode)
    precondition(calls.filter { $0.last == "destroy" }.count == (destroys.contains(mode) ? 1 : 0), mode)
    precondition(failed == (mode != "normal"), mode)
    if mode == "blocked" { precondition(calls.isEmpty) }
    if mode == "overlay changed before create" { precondition(calls == [["-l"]]) }
}
print("PASS \(modes.count) simulated lease lifecycles: partial setup, guarded cleanup, reused interface and policy changes")
