// These tests do not use radios or sealing. The runner compiles the production
// RecordByteStream class + actual ByteStream protocol with deterministic callbacks.
import Foundation

final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [Data] = [], closes = 0, terminationCalls = 0
    private var reads: [(Data?, Bool, Bool)] = []
    private var writes: [Bool] = []
    func send(_ d: Data) -> Bool { lock.withLock { sent.append(d) }; return true }
    func close() { lock.withLock { closes += 1 } }
    func ended(_ e: Error?) { lock.withLock { terminationCalls += 1 } }
    func noteRead(_ data: Data?, _ complete: Bool, _ error: Error?) {
        lock.withLock { reads.append((data, complete, error != nil)) }
    }
    func noteWrite(_ error: Error?) { lock.withLock { writes.append(error == nil) } }
    func verdict(_ mode: String) -> String {
        lock.withLock {
            var errors: [String] = []
            if sent != [Data([1])] { errors.append("retired write reached underlying link") }
            if writes != [true, false] { errors.append("retired write reported success") }
            if closes != 1 { errors.append("underlying close count: \(closes)") }
            if mode == "remote" {
                if terminationCalls != 1 { errors.append("remote end was not exactly once") }
                if reads.count != 2 || reads[0].0 != Data([2]) || reads[0].1 || reads[0].2
                    || reads[1].0 != nil || !reads[1].1 || !reads[1].2 {
                    errors.append("buffered byte then remote error order violated")
                }
            } else {
                if terminationCalls != 0 { errors.append("local cancel triggered a remote terminal callback") }
                if reads.count != 2 || reads.contains(where: { $0.0 != nil || !$0.1 || $0.2 }) {
                    errors.append("cancelled read returned data or failed to complete")
                }
            }
            return errors.isEmpty ? "PASS" : errors.joined(separator: "; ")
        }
    }
}
enum FixtureFailure: Error { case ended }
let mode = CommandLine.arguments[1]
let c = Capture()
let stream = RecordByteStream(sendRecord: c.send, closeLink: c.close)
stream.onTerminated = { c.ended($0) }
stream.send(Data([1]), isComplete: false, completion: { c.noteWrite($0) })
if mode == "remote" {
    stream.deliver(Data([2])) // already received: flush before observing remote error
    stream.terminate(FixtureFailure.ended)
    stream.terminate(nil)
    stream.deliver(Data([3])) // already scheduled on the underlying queue
    stream.receive(maximumLength: 8, completion: { c.noteRead($0, $1, $2) })
    stream.receive(maximumLength: 8, completion: { c.noteRead($0, $1, $2) })
} else {
    stream.receive(maximumLength: 8, completion: { c.noteRead($0, $1, $2) })
    stream.cancel()
    stream.deliver(Data([3]))
    stream.receive(maximumLength: 8, completion: { c.noteRead($0, $1, $2) })
    stream.terminate(FixtureFailure.ended)
}
stream.send(Data([4]), isComplete: false, completion: { c.noteWrite($0) })
DispatchQueue.concurrentPerform(iterations: 8) { _ in stream.cancel() }
let result = c.verdict(mode)
print("\(mode): \(result)")
exit(result == "PASS" ? 0 : 1)
