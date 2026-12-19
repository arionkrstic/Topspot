import Foundation

/// One BLE data session and its sealed outbound backlog, for the Mac client and the iPhone
/// gateway (docs/BLE-DATA-CHANNEL.md). It replaces the pair each app kept by hand, a
/// `SecureStreamSession?` struct plus a `SealedBacklog`, with calls that cannot be misused:
///
/// - The session's sealed output goes straight to the backlog inside each call, so a caller
///   never holds output to queue or a session copy to store back. Storing the struct back
///   before taking its output once made every send repeat earlier records (commit 8311279).
/// - A final class, so the session has one owner and is mutated in place: no copy can go
///   stale, and a held partial record is never copied on a read.
/// - `receive` queues the session's output (and offers it to the radio) before it returns
///   the records, so a reply the session wrote always goes out ahead of anything the caller
///   sends in answer to those records.
/// - The first failure (the session refused, or the backlog passed `backlogLimit`) is thrown
///   once, by the call that caused it. The channel then drops its backlog, writes nothing
///   more, and every later call does nothing and throws nothing, as a `nil` session did in the
///   apps, so one failure is never reported twice. `close()` does the same without a failure.
///
/// `write` hands one sealed chunk to the radio (`send(_:on: .data)`) and returns false when it
/// has no room; the chunk then waits, in order, for `drain()` on the radio's space callback.
/// Main queue only, like the apps. Status: Linux tests only; not yet compiled on an Apple SDK.
public final class BluetoothDataChannel {
    /// The bound on sealed bytes waiting for the radio, as `SealedBacklog.limit`. Dropping
    /// sealed bytes would corrupt the stream, so passing it fails the channel instead.
    public static let backlogLimit = 1 << 20

    public enum Failure: Error, Equatable, Sendable {
        /// The session refused: a failed handshake, tampering, replay, a missed ready
        /// deadline, or a send before the session is ready.
        case session
        /// Sealed output passed `backlogLimit` while the radio had no room.
        case backlogOverflow
    }

    /// What one read produced, after the session's output was queued.
    public struct Inbound: Equatable {
        /// Application bytes from complete records, in order.
        public var records: [Data]
        /// This read made the session ready (the client read message 2; the gateway opened
        /// the key confirmation). True at most once per channel.
        public var becameEstablished: Bool

        public init(records: [Data] = [], becameEstablished: Bool = false) {
            self.records = records
            self.becameEstablished = becameEstablished
        }
    }

    private enum State { case open, failed(Failure), closed }

    private var session: SecureStreamSession
    private var state = State.open
    private let write: (Data) -> Bool
    /// Sealed chunks waiting for the radio, oldest at `head`. Slots before `head` were written
    /// and hold empty `Data`; they are cut off when the queue empties or once they are at least
    /// half of it, so taking a chunk is O(1) amortised, where `removeFirst()` moved the whole
    /// backlog each time (O(n²) to drain a full backlog of small chunks).
    private var chunks: [Data] = []
    private var head = 0
    private var draining = false

    /// Sealed bytes waiting for room in the radio's flow controller; 0 once failed or closed.
    public private(set) var backlogBytes = 0

    /// Takes over `session` (set its `readyDeadline` first) and queues its pending output, the
    /// client's message 1, without writing it: store the channel, and its stream, then call
    /// `drain()`, so a close that the write causes (a flow failure the radio's pump reports)
    /// finds this channel rather than being undone by storing it afterwards.
    public init(session: SecureStreamSession, write: @escaping (Data) -> Bool) {
        self.session = session
        self.write = write
        let first = self.session.takeOutput()  // message 1 is far below the bound
        if !first.isEmpty { chunks = [first]; backlogBytes = first.count }
    }

    /// Open and ready for records.
    public var isEstablished: Bool { isOpen && session.isEstablished }
    public var isOpen: Bool {
        if case .open = state { return true }
        return false
    }
    /// The failure this channel threw, if any; it stays.
    public var failure: Failure? {
        if case .failed(let failure) = state { return failure }
        return nil
    }
    public var hasFailed: Bool { failure != nil }

    /// Seals `plaintext` and queues it behind any earlier output. Throws `Failure` once on
    /// the first failure; does nothing once failed or closed.
    public func send(_ plaintext: Data) throws {
        guard isOpen else { return }
        do {
            try session.send(plaintext)
        } catch {
            throw fail(.session)
        }
        try queue(session.takeOutput())
    }

    /// Feeds bytes read from the radio. The session's output is queued and offered to the
    /// radio before this returns, so it goes out ahead of anything sent in answer to the
    /// records. `now` enforces the session's `readyDeadline` (the gateway's arm); leave it
    /// `nil` where none is set. Throws `Failure` once on the first failure, and returns no
    /// records then (a backlog overflow drops the read's records with the path). Returns
    /// nothing once failed or closed, including when writing the output closed it. A `receive`
    /// from inside `write` returns its records before this one returns its own, so an adapter
    /// whose write can deliver a read synchronously must queue that read instead.
    public func receive(_ bytes: Data, now: TimeInterval? = nil) throws -> Inbound {
        guard isOpen else { return Inbound() }
        let wasEstablished = session.isEstablished
        let records: [Data]
        do {
            if let now { records = try session.receive(bytes, now: now) } else { records = try session.receive(bytes) }
        } catch {
            throw fail(.session)
        }
        // Decided before the output is written: a `receive` from inside `write` may make the
        // session ready, and reports that itself, so this read must not report it again.
        let becameEstablished = !wasEstablished && session.isEstablished
        try queue(session.takeOutput())
        guard isOpen else { return Inbound() }  // the write closed it; the close was reported there
        return Inbound(records: records, becameEstablished: becameEstablished)
    }

    /// Offers waiting chunks to `write`, oldest first, until it refuses one. Call it when the
    /// radio has room. A call from inside `write` does nothing (the outer drain goes on), so
    /// no chunk is offered twice.
    public func drain() {
        guard isOpen, !draining else { return }
        draining = true
        defer { draining = false }
        while isOpen, head < chunks.count {
            let next = chunks[head]
            guard write(next) else { return }
            // `write` may have closed the channel, which already emptied the backlog. A send
            // from inside `write` only appends behind `next`, so `head` still points at it.
            guard isOpen else { return }
            removeHead()
            backlogBytes -= next.count
        }
    }

    /// Drops the oldest chunk, which was just written.
    private func removeHead() {
        chunks[head] = Data()  // free the written bytes now, not at the next cut
        head += 1
        if head == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 32, head * 2 >= chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
    }

    /// Ends the channel without a failure: the backlog is dropped and nothing more is written
    /// or read. Does nothing once failed or closed. What the radio already holds is the
    /// adapter's to cancel (`cancelPendingData()`).
    public func close() {
        guard isOpen else { return }
        state = .closed
        dropBacklog()
    }

    /// Appends sealed output and drains. Past `backlogLimit` the backlog is dropped and the
    /// channel fails, as `SealedBacklog.append` returning false did in the apps.
    private func queue(_ bytes: Data) throws {
        guard !bytes.isEmpty else { return }
        chunks.append(bytes)
        backlogBytes += bytes.count
        guard backlogBytes <= Self.backlogLimit else { throw fail(.backlogOverflow) }
        drain()
    }

    private func fail(_ failure: Failure) -> Failure {
        state = .failed(failure)
        dropBacklog()
        return failure
    }

    private func dropBacklog() {
        chunks.removeAll()
        head = 0
        backlogBytes = 0
    }
}
