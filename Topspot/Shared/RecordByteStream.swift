import Foundation
import PassthroughCore

/// Presents an authenticated Topspot data link (sealed records over peer Wi-Fi, USB or
/// BLE) as the inherited `ByteStream`, so the inherited `Mux` and `SOCKS5Server` run on
/// top of it unchanged. Records arrive through `deliver`; the link's own sealing and
/// ordering guarantees apply underneath.
///
/// Status: not yet compiled on an Apple SDK.
final class RecordByteStream: ByteStream, @unchecked Sendable {
    typealias Receiver = @Sendable (Data?, Bool, Error?) -> Void

    private let lock = NSLock()
    private var pending = Data()
    private var waiting: [(maximum: Int, completion: Receiver)] = []
    private var finished = false
    private var failure: Error?
    private var cancelled = false
    private var _onTerminated: (@Sendable (Error?) -> Void)?
    private let sendRecord: (Data) -> Bool
    private let closeLink: () -> Void

    var onTerminated: (@Sendable (Error?) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onTerminated }
        set { lock.lock(); _onTerminated = newValue; lock.unlock() }
    }

    /// - Parameters:
    ///   - sendRecord: seals and writes one chunk; false if the link refused it.
    ///   - closeLink: tears the link down.
    init(sendRecord: @escaping (Data) -> Bool, closeLink: @escaping () -> Void) {
        self.sendRecord = sendRecord
        self.closeLink = closeLink
    }

    /// Plaintext from the link.
    func deliver(_ data: Data) {
        lock.lock()
        pending.append(data)
        let ready = drainLocked()
        lock.unlock()
        ready.forEach { $0() }
    }

    /// The link ended underneath (not after `cancel`).
    func terminate(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        failure = error
        let ready = drainLocked()
        let callback = cancelled ? nil : _onTerminated
        lock.unlock()
        ready.forEach { $0() }
        callback?(error)
    }

    func receive(maximumLength: Int, completion: @escaping Receiver) {
        lock.lock()
        waiting.append((maximumLength, completion))
        let ready = drainLocked()
        lock.unlock()
        ready.forEach { $0() }
    }

    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        if let data, !data.isEmpty, !sendRecord(data) {
            completion(DataLinkClosed())
            return
        }
        completion(nil)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        finished = true
        let ready = drainLocked()
        lock.unlock()
        ready.forEach { $0() }
        closeLink()
    }

    /// Pairs waiting reads with buffered bytes. Returns callbacks to run unlocked.
    private func drainLocked() -> [() -> Void] {
        var ready: [() -> Void] = []
        while let next = waiting.first {
            if !pending.isEmpty {
                let count = min(next.maximum, pending.count)
                let chunk = Data(pending.prefix(count))
                pending = Data(pending.dropFirst(count))
                waiting.removeFirst()
                ready.append { next.completion(chunk, false, nil) }
            } else if finished {
                waiting.removeFirst()
                let error = failure
                ready.append { next.completion(nil, true, error) }
            } else {
                break
            }
        }
        return ready
    }
}

struct DataLinkClosed: Error {}
