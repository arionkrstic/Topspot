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
