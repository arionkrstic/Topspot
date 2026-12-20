import Foundation
import PassthroughCore
import TopspotNetwork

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
    /// Bytes taken from the front of `pending` since it last had fresh storage. A partial read
    /// leaves `pending` as a slice of the same storage, so the rest is not copied on every read;
    /// once this reaches `compactAfter` and what is left, the rest is copied once to fresh
    /// storage so the read part is freed. That copy is never larger than the bytes read since
    /// the last one, so a record costs linear time however small the reads.
    private var pendingRead = 0
    private static let compactAfter = 64 * 1024
    private var waiting: [(maximum: Int, completion: Receiver)] = []
    private var finished = false
    private var failure: Error?
    private var cancelled = false
    private var _onTerminated: (@Sendable (Error?) -> Void)?
    private let sendRecord: (Data) -> Bool
    private let closeLink: () -> Void

    var onTerminated: (@Sendable (Error?) -> Void)? {
        get { lock.withLock { _onTerminated } }
        set { lock.withLock { _onTerminated = newValue } }
    }

    /// - Parameters:
    ///   - sendRecord: seals and writes one chunk; false if the link refused it.
    ///   - closeLink: tears the link down.
    init(sendRecord: @escaping (Data) -> Bool, closeLink: @escaping () -> Void) {
        self.sendRecord = sendRecord
        self.closeLink = closeLink
    }

    /// Plaintext from the link. Into an empty buffer it is kept as is, not copied.
    func deliver(_ data: Data) {
        update {
            // Data queued by the transport before retirement can arrive late.
            // It must never turn EOF or cancellation back into a readable stream.
            guard !finished else { return }
            if pending.isEmpty {
                pending = data
                pendingRead = 0
            } else {
                pending.append(data)
            }
        }
    }

    /// The link ended underneath (not after `cancel`).
    func terminate(_ error: Error?) {
        var callback: (@Sendable (Error?) -> Void)?
        update {
            guard !finished else { return }
            finished = true
            failure = error
            callback = cancelled ? nil : _onTerminated
        }
        callback?(error)
    }

    func receive(maximumLength: Int, completion: @escaping Receiver) {
        update { waiting.append((maximumLength, completion)) }
    }

    func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        // Do not call external send/close callbacks while holding the state
        // lock: adapters are allowed to signal termination synchronously.
        guard lock.withLock({ !finished }) else { completion(DataLinkClosed()); return }
        let refused = data.map { !$0.isEmpty && !sendRecord($0) } ?? false
        completion(refused ? DataLinkClosed() : nil)
    }

    func cancel() {
        var shouldClose = false
        update {
            guard !cancelled else { return }
            cancelled = true
            finished = true
            pending = Data()
            pendingRead = 0
            shouldClose = true
        }
        if shouldClose { closeLink() }
    }

    /// Applies `change` under the lock, then runs the reads it made ready, unlocked. A change
    /// that alters nothing readies nothing: once finished, no read is left waiting.
    private func update(_ change: () -> Void) {
        lock.lock()
        change()
        let ready = drainLocked()
        lock.unlock()
        ready.forEach { $0() }
    }

    /// Pairs waiting reads with buffered bytes. Returns callbacks to run unlocked.
    private func drainLocked() -> [() -> Void] {
        var ready: [() -> Void] = []
        while let next = waiting.first {
            if !pending.isEmpty {
                // A read that takes everything gets the buffer itself, which may be a slice that
                // does not start at index 0: the only reader, PassthroughCore's `Mux`, appends it
                // to its own buffer and never indexes from 0. A part is copied out, to fresh
                // storage starting at 0 as before, so no later `deliver` has to copy `pending`
                // because a reader still holds a slice of it. The rest stays a slice (no copy).
                let chunk: Data
                if next.maximum >= pending.count {
                    chunk = pending
                    pending = Data()
                    pendingRead = 0
                } else {
                    chunk = Data(pending.prefix(next.maximum))
                    pending = pending.dropFirst(next.maximum)
                    pendingRead += next.maximum
                    if pendingRead >= Self.compactAfter, pendingRead >= pending.count {
                        pending = Data(pending)
                        pendingRead = 0
                    }
                }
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

extension RecordByteStream {
    /// Over a bound peer Wi-Fi or USB link: writes and the close reach the link on the main
    /// queue, and a write is refused once the link is gone.
    convenience init(link: SecureConnection) {
        self.init(sendRecord: { [weak link] bytes in
            DispatchQueue.main.async { link?.send(bytes) }
            return link != nil
        }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
    }

    /// Over a BLE data session, on the main queue. Only the stream made here may use or close
    /// the BLE path: a mux still holding an older, detached stream must not write into, or
    /// close, a newer BLE session. `current` reads the owner's BLE stream at that moment.
    static func forBluetoothSession<Owner: AnyObject>(owner: Owner, current: @escaping (Owner) -> RecordByteStream?,
                                                      send: @escaping (Owner, Data) -> Void,
                                                      close: @escaping (Owner) -> Void) -> RecordByteStream {
        weak var made: RecordByteStream?
        let whileCurrent: (@escaping (Owner) -> Void) -> Void = { [weak owner] body in
            DispatchQueue.main.async {
                guard let owner, let made, current(owner) === made else { return }
                body(owner)
            }
        }
        let stream = RecordByteStream(sendRecord: { bytes in
            whileCurrent { send($0, bytes) }
            return true
        }, closeLink: { whileCurrent(close) })
        made = stream
        return stream
    }
}
