import Foundation
let session = UUID(), other = UUID()
var gate = GatewayRefreshGate()
func expect(_ okay: Bool, _ label: String) {
    if !okay { print("FAIL:", label); exit(1) }
}
expect(gate.issue(now: 1, span: 120) == nil, "no ticket on cold launch")
gate.start(session)
let a = gate.issue(now: 1, span: 120)!
expect(!gate.take(session: other, ticket: a, now: 2), "wrong session")
expect(!gate.take(session: session, ticket: UUID(), now: 2), "wrong observation")
expect(gate.take(session: session, ticket: a, now: 2), "first tap accepted")
expect(!gate.take(session: session, ticket: a, now: 2), "double tap")
let b = gate.issue(now: 2, span: 120)!
expect(!gate.take(session: session, ticket: b, now: 2.001), "spam across new widget generations")
expect(gate.take(session: session, ticket: b, now: 8), "cooldown ends")
let c = gate.issue(now: 10, span: 4)!
expect(!gate.take(session: session, ticket: c, now: 9.9), "time before issue")
expect(!gate.take(session: session, ticket: c, now: 14), "stale at exact boundary")
let d = gate.issue(now: 20, span: 120)!
gate.start(other)
expect(!gate.take(session: session, ticket: d, now: 21), "old generation after restart")
_ = gate.issue(now: 25, span: 8); gate.end()
expect(gate.ticket == nil && gate.session == nil, "stop invalidates ticket and link")
for s in ["topspot://session/","topspot://session/garbage","https://session/\(session)",
          "topspot://session/\(session)/stop","topspot://session/\(session)?run=1",
          "topspot://p@session/\(session)", "topspot://session:2/\(session)",
          "topspot://session/\(session)#connect", "topspot://session/\(session)/",
          "topspot://session/%2e%2e/\(session)"] {
    expect(GatewaySessionLink.id(URL(string: s)!) == nil, "invalid session link")
}
expect(GatewaySessionLink.id(GatewaySessionLink.url(session)!) == session, "exact session link")
print("Gateway refresh, replay, cooldown, expiry, retirement and read-only links passed.")
var control = GatewayControlEpoch<String>()
expect(!control.changed(peer: nil, authenticated: false), "no generation churn while waiting")
expect(!control.changed(peer: nil, authenticated: true), "authentication cannot exist without identity")
expect(control.changed(peer: "a", authenticated: true), "first verified control peer")
expect(!control.changed(peer: "a", authenticated: true), "duplicate observation")
expect(control.changed(peer: "a", authenticated: false), "invalidate on loss even if peer held")
expect(control.changed(peer: "a", authenticated: true), "re-auth invalidates reconnect generation")
expect(control.changed(peer: "b", authenticated: true), "replace same-count peer with identical summary")
expect(control.changed(peer: nil, authenticated: false), "detach")
print("Peer loss, replacement and reauthentication invalidate the prior display generation.")
