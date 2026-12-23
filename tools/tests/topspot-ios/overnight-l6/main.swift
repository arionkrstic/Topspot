import Foundation
let session = UUID(), other = UUID()
var gate = GatewayRefreshGate()
func expect(_ okay: Bool, _ label: String) {
    if !okay { print("FAIL:", label); exit(1) }
}
func publish(now: TimeInterval, span: TimeInterval) -> UUID? {
    guard let session = gate.session, let value = gate.prepare(now: now, span: span) else { return nil }
    gate.beginSubmission(value); gate.finishSubmission(for: session)
    return value.id
}
expect(publish(now: 1, span: 120) == nil, "no ticket on cold launch")
gate.start(session)
let a = publish(now: 1, span: 120)!
expect(!gate.take(session: other, ticket: a, now: 2), "wrong session")
expect(!gate.take(session: session, ticket: UUID(), now: 2), "wrong observation")
expect(gate.take(session: session, ticket: a, now: 2), "first tap accepted")
expect(!gate.take(session: session, ticket: a, now: 2), "double tap")
let b = publish(now: 2, span: 120)!
expect(!gate.take(session: session, ticket: b, now: 2.001), "spam across new widget generations")
expect(gate.take(session: session, ticket: b, now: 8), "cooldown ends")
let c = publish(now: 10, span: 4)!
expect(!gate.take(session: session, ticket: c, now: 9.9), "time before issue")
expect(!gate.take(session: session, ticket: c, now: 14), "stale at exact boundary")
let d = publish(now: 20, span: 120)!
gate.start(other)
expect(!gate.take(session: session, ticket: d, now: 21), "old generation after restart")
let beforeStop = publish(now: 25, span: 8)!; gate.end()
expect(gate.session == nil && !gate.take(session: other, ticket: beforeStop, now: 26), "stop invalidates ticket and link")
// The SDK may suspend after handing off a card. The OS can display either
// submitted snapshot, but never one still waiting in the local queue.
gate.start(session)
let displayed = publish(now: 30, span: 100)!
let newCard = gate.prepare(now: 31, span: 80)!
let notSent = gate.prepare(now: 32, span: 70)!
gate.beginSubmission(newCard)
expect(!gate.take(session: session, ticket: notSent.id, now: 32), "queued ticket is not visible")
expect(gate.take(session: session, ticket: newCard.id, now: 32), "OS can show the in-flight card")
expect(!gate.take(session: session, ticket: displayed, now: 33), "one cooldown across both")
gate.finishSubmission(for: session)
expect(!gate.take(session: session, ticket: newCard.id, now: 40), "completion cannot re-arm a tapped ticket")
expect(!gate.take(session: session, ticket: displayed, now: 40), "replaced card retired")
gate.start(other)
let nextCard = gate.prepare(now: 100, span: 2)!
gate.beginSubmission(nextCard)
gate.finishSubmission(for: session) // retired SDK call must not touch the new generation
gate.finishSubmission(for: other)
expect(!gate.take(session: other, ticket: nextCard.id, now: 102), "queued time does not extend expiry")
let stillVisible = publish(now: 103, span: 20)!
let freshCard = gate.prepare(now: 104, span: 10)!
gate.beginSubmission(freshCard)
gate.finishSubmission(for: session)
expect(gate.take(session: other, ticket: stillVisible, now: 105), "late completion must leave the new visible card intact")
gate.finishSubmission(for: other)
expect(gate.take(session: other, ticket: freshCard.id, now: 111), "current completion activates the replacement")
gate.end()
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
