// This is a fake ActivityKit sink with deliberately delayed completion, not OS evidence.
import Foundation
var sent: [Int] = [], acks: [String: [Bool]] = [:]
var callbacks: [(Bool) -> Void] = []
let queue = GatewayLatestDelivery<Int> { n, done in sent.append(n); callbacks.append(done) }
func receipt(_ key: String) -> (Bool) -> Void { { acks[key, default: []].append($0) } }

queue.offer(0, receipt: receipt("active")); queue.offer(1, receipt: receipt("superseded"))
for i in 2..<50_000 { queue.offer(i) }
queue.offer(50_000, receipt: receipt("latest"))
precondition(sent == [0] && acks == ["superseded": [false]])
callbacks[0](true); callbacks[0](true)
precondition(sent == [0, 50_000] && acks["active"] == [true])
queue.offer(50_001, receipt: receipt("retired queued")); queue.retire(); callbacks[1](true)
queue.offer(50_002, receipt: receipt("retired offered"))
precondition(acks["latest"] == [false] && acks["retired queued"] == [false] && acks["retired offered"] == [false])
precondition(sent == [0, 50_000])
let bounded = GatewayRefreshReceipt(receipt("timeout first"))
bounded.finish(false); bounded.finish(true)
let success = GatewayRefreshReceipt(receipt("completion first"))
success.finish(true); success.finish(false)
precondition(acks["timeout first"] == [false] && acks["completion first"] == [true])
print("Coalesced 50,001 observations into 2 SDK calls; superseded, retired and late receipts fail closed.")


let skipped = GatewayLatestDelivery<Int> { _, done in done(false); done(true) }
skipped.offer(9, receipt: receipt("not handed to SDK"))
precondition(acks["not handed to SDK"] == [false])
var external: [(Bool) -> Void] = []
let maySkip = GatewayLatestDelivery<Int> { _, done in external.append(done) }
maySkip.offer(10, receipt: receipt("skipped active")); maySkip.offer(11, receipt: receipt("next submitted"))
external[0](false); external[1](true)
precondition(acks["skipped active"] == [false] && acks["next submitted"] == [true])
print("Skipped SDK submission cannot acknowledge success or leave a later receipt waiting.")

// This is the actual process registry invoked by the App Intent. Only the OS invocation
// and the ActivityKit sink are substituted; stale/dropped replies cannot imply success.
@MainActor func checkProcessContract() async {
    let registry = GatewayRefreshRegistry { expire in DispatchQueue.main.async(execute: expire) }
    let id = UUID(), other = UUID()
    let cold = await registry.refresh(id, UUID()); precondition(!cold)

    var gate = GatewayRefreshGate()
    gate.start(id)
    let initialTicket = gate.prepare(now: 6, span: 30)!
    gate.beginSubmission(initialTicket); gate.finishSubmission(for: id)
    let first = initialTicket.id
    var localReads = 0
    let sdk = GatewayLatestDelivery<Int> { _, done in done(true) }
    registry.install(id) { sid, observation, reply in
        guard gate.take(session: sid, ticket: observation, now: 7) else { return false }
        localReads += 1
        sdk.offer(localReads, receipt: reply)
        return true
    }
    let wrongSession = await registry.refresh(other, first)
    let wrongTicket = await registry.refresh(id, UUID())
    precondition(!wrongSession && !wrongTicket && localReads == 0)
    let handled = await registry.refresh(id, first)
    let replayed = await registry.refresh(id, first)
    precondition(handled && !replayed && localReads == 1)

    var late: ((Bool) -> Void)?
    registry.install(other) { _, _, reply in late = reply; return true }
    let old = await registry.refresh(id, first)
    let timedOut = await registry.refresh(other, UUID())
    precondition(!old && !timedOut); late?(true)
    registry.install(other) { _, _, reply in registry.remove(other); reply(true); return true }
    let retired = await registry.refresh(other, UUID())
    precondition(!retired)
    print("Real app-process registry → gate → publisher: only current authorized observation acknowledged; retired, cold, timeout and replay rejected.")
}

// Hard fail if a future regression drops a checked continuation, without waiting forever.
DispatchQueue.global().asyncAfter(deadline: .now() + 5) { print("FAIL: no registry outcome"); exit(1) }
Task { @MainActor in await checkProcessContract(); exit(0) }
dispatchMain()
