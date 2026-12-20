// This is a fake ActivityKit sink with deliberately delayed completion, not OS evidence.
import Foundation
var sent: [Int] = [], acks: [String: [Bool]] = [:]
var callbacks: [() -> Void] = []
let queue = GatewayLatestDelivery<Int> { n, done in sent.append(n); callbacks.append(done) }
func receipt(_ key: String) -> (Bool) -> Void { { acks[key, default: []].append($0) } }

queue.offer(0, receipt: receipt("active")); queue.offer(1, receipt: receipt("superseded"))
for i in 2..<50_000 { queue.offer(i) }
queue.offer(50_000, receipt: receipt("latest"))
precondition(sent == [0] && acks == ["superseded": [false]])
callbacks[0](); callbacks[0]()
precondition(sent == [0, 50_000] && acks["active"] == [true])
queue.offer(50_001, receipt: receipt("retired queued")); queue.retire(); callbacks[1]()
queue.offer(50_002, receipt: receipt("retired offered"))
precondition(acks["latest"] == [false] && acks["retired queued"] == [false] && acks["retired offered"] == [false])
precondition(sent == [0, 50_000])
let bounded = GatewayRefreshReceipt(receipt("timeout first"))
bounded.finish(false); bounded.finish(true)
let success = GatewayRefreshReceipt(receipt("completion first"))
success.finish(true); success.finish(false)
precondition(acks["timeout first"] == [false] && acks["completion first"] == [true])
print("Coalesced 50,001 observations into 2 SDK calls; superseded, retired and late receipts fail closed.")
