import Foundation

var count = 0, failures = 0
func check(_ predicate: Bool, _ name: String) {
    count += 1
    if !predicate { failures += 1; print("FAIL: " + name) }
}
let w = USBLink(), clock = DispatchQueue.main
let device = Device(id: 3, isUSB: true, productID: 1)
let other = Device(id: 4, isUSB: true, productID: 1)
var emitted: [USBLink.Attachment] = []
w.onAttachmentChanged = { emitted.append($0) }
w.start()
let first = USBMux.subscriptions[0]
first(.listening); first(.attached(device)); clock.drain()
check(w.attachment == .one && emitted == [.one], "current watcher publishes the connected phone")
first(.failed(USBMux.MuxError.timeout)); first(.listening); first(.attached(other)); clock.drain()
check(w.attachment == .unavailable && emitted == [.one, .unavailable],
      "events draining behind terminal failure must not advertise a ghost cable")
check(clock.timers.count == 1, "a failed watch schedules exactly one retry")
clock.fireTimers()
check(USBMux.subscriptions.count == 2, "retry creates one replacement subscription")
let second = USBMux.subscriptions[1]
second(.listening); second(.attached(device)); clock.drain()
check(w.attachment == .one, "replacement subscription recovers and enumerates attached phone")
var bound: SecureConnection?, linkClosed = 0
w.open(sessionHash: Data(), identity: .init(), gatewayKey: Data(), onEvent: { _ in linkClosed += 1 }) {
    if case .success(let link) = $0 { bound = link }
}
clock.drain()
check(bound != nil, "controlled current USB path established")
let before = emitted
first(.detached(device.id)); first(.attached(other)); first(.failed(USBMux.MuxError.timeout)); clock.drain()
check(w.attachment == .one && emitted == before, "old watch cannot rewrite current attachment")
check(bound?.closed == false && linkClosed == 0, "old ID-matched detach must not close the newly opened cable path")
check(clock.timers.isEmpty, "old failure cannot restart the healthy replacement watch")
second(.detached(device.id)); clock.drain()
check(w.attachment == .none && bound?.closed == true && linkClosed == 1,
      "actual current detach closes exactly once and reports no phone")
second(.failed(USBMux.MuxError.timeout)); clock.drain()
w.stop(); w.start()
let third = USBMux.subscriptions.last!
third(.listening); third(.attached(other)); second(.detached(other.id)); clock.drain()
check(w.attachment == .one, "stop/restart rejects the prior watch even when the same ID is reused")
let n = USBMux.subscriptions.count
clock.fireTimers()
check(USBMux.subscriptions.count == n, "cancelled prior retry does not replace the explicitly started watcher")
w.stop()
third(.attached(device)); clock.drain()
check(w.attachment == .none, "events after Stop cannot publish an attachment")
let priorWatchCount = USBMux.subscriptions.count
w.start(); w.start()
check(USBMux.subscriptions.count == priorWatchCount + 1, "starting a running watcher does not discard its subscription")
w.stop()
if failures != 0 { exit(1) }
print("PASS: \(count) Mac USB watcher assertions; delayed failure, replacement, controlled open and detach, and Stop use only inert adapters.")
