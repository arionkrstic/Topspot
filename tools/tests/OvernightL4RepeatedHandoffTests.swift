import Foundation
import XCTest
import TopspotCore
import PassthroughCore

/// The application ResumeBridge and both inherited production muxes; complete data-link
/// generations below them are in-memory and intentionally neither Network.framework nor radios.
final class OvernightL4RepeatedHandoffTests: XCTestCase {
    private struct FixedClockJitter: RandomSource { mutating func nextUnit() -> Double { 0.5 } }
    private typealias Completion = @Sendable (Data?, Bool, Error?) -> Void

    private final class Value<T>: @unchecked Sendable {
        private var contents: T
        private let lock = NSLock()
        init(_ initial: T) { contents = initial }
        var value: T { lock.withLock { contents } }
        func set(_ replacement: T) { lock.withLock { contents = replacement } }
    }

    private final class End: ByteStream, @unchecked Sendable {
        private let lock = NSLock()
        weak var peer: End?
        private var held = false
        func holdReads() { lock.withLock { held = true } }
        private var reader: (Int, Completion)?
        private var buffer = Data()
        private var terminated: (@Sendable (Error?) -> Void)?
        var onTerminated: (@Sendable (Error?) -> Void)? {
            get { lock.withLock { terminated } }
            set { lock.withLock { terminated = newValue } }
        }

        static func pair() -> (out: End, back: End) {
            let a = End(), b = End(); a.peer = b; b.peer = a
            return (a, b)
        }

        func receive(maximumLength: Int, completion: @escaping Completion) {
            lock.withLock { reader = (maximumLength, completion) }; pump()
        }

        func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
            guard let peer, let data else { return completion(MuxError.linkClosed) }
            peer.lock.withLock { peer.buffer.append(data) }
            peer.pump()
            completion(nil)
        }

        private func pump() {
            guard let (deliver, bytes) = popRead(whenHeld: false) else { return }
            deliver(bytes, false, nil)
        }

        /// Captures real queued frame bytes and a callback that belonged to the old link.
        /// Releasing the callback later models completion delivery after the old link closed.
        func pendingOldRead() -> (() -> Void)? {
            guard let (deliver, bytes) = popRead(whenHeld: true) else { return nil }
            return { deliver(bytes, false, nil) }
        }

        private func popRead(whenHeld: Bool) -> (Completion, Data)? {
            lock.withLock {
                guard held == whenHeld, let (limit, deliver) = reader, !buffer.isEmpty else { return nil }
                reader = nil
                let count = min(limit, buffer.count)
                let bytes = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                return (deliver, bytes)
            }
        }

        func cancel() { lock.withLock { reader = nil; buffer = Data() } }
        func signalFailure() { onTerminated?(MuxError.linkClosed) }
    }

    private func bytes(_ first: Int, count: Int) -> Data {
        var result = Data(capacity: count * 4)
        for i in first..<(first + count) {
            var word = UInt32(i).bigEndian
            withUnsafeBytes(of: &word) { result.append(contentsOf: $0) }
        }
        return result
    }

    private func send(_ value: Data, _ stream: MuxStream) {
        let done = expectation(description: "bounded chunk enqueued")
        stream.send(value, isComplete: false) { error in XCTAssertNil(error); done.fulfill() }
        wait(for: [done], timeout: 3)
    }

    private func read(_ length: Int, from stream: MuxStream) -> Data {
        var seen = Data()
        while seen.count < length {
            let done = expectation(description: "data for one continuous stream")
            let next = Value<Data?>(nil)
            stream.receive(maximumLength: min(7001, length - seen.count)) { bytes, ended, error in
                XCTAssertNil(error); XCTAssertFalse(ended); next.set(bytes); done.fulfill()
            }
            guard XCTWaiter.wait(for: [done], timeout: 3) == .completed,
                  let payload = next.value, !payload.isEmpty else {
                XCTFail("bounded read stopped at \(seen.count)/\(length)"); break
            }
            seen += payload
        }
        return seen
    }

    private func states(of mux: Mux) -> [MuxStreamState] {
        let done = expectation(description: "detached stream offsets"), out = Value<[MuxStreamState]>([])
        mux.streamStates { positions in out.set(positions); done.fulfill() }
        wait(for: [done], timeout: 3)
        return out.value
    }

    private func transmitted(_ positions: [MuxStreamState]) throws -> [MuxStreamState] {
        let wire = try ResumeRecord.encode(positions.map(StreamPosition.init))
        return try ResumeRecord.decode(wire).map(\.muxState)
    }

    // Model a server that closes its response before an upload ends. Its credit
    // update is still in transit when the Mac has seen and sent both FINs.
    func testLateWindowCannotResetACompletedUploadStillDrainingOnPhone() throws {
        let link = End.pair(), held = Value<MuxStream?>(nil)
        let mac = Mux(transport: link.out, isOpener: true, queue: DispatchQueue(label: "test.mac"))
        let phone = Mux(transport: link.back, isOpener: false, queue: DispatchQueue(label: "test.phone"))
        defer { mac.close(); phone.close() }
        let opened = expectation(description: "phone accepted stream")
        phone.onOpen = { _, stream in held.set(stream); opened.fulfill() }
        mac.start(); phone.start()
        let m = mac.open(port: MuxSession.socksPort)
        wait(for: [opened], timeout: 3)
        let p = try XCTUnwrap(held.value)
        let reset = Value(false)
        p.onTerminated = { _ in reset.set(true) }
        let eof = expectation(description: "early download FIN")
        m.receive(maximumLength: 1) { _, end, error in
            XCTAssertTrue(end); XCTAssertNil(error); eof.fulfill()
        }
        p.send(nil, isComplete: true) { XCTAssertNil($0) }
        wait(for: [eof], timeout: 3)
        link.out.holdReads()
        let first = Data(repeating: 17, count: 65536)
        send(first, m)
        XCTAssertEqual(read(first.count, from: p), first)
        let delayedWindow = try XCTUnwrap(link.out.pendingOldRead())
        let tail = Data(repeating: 22, count: 8192)
        m.send(tail, isComplete: true) { XCTAssertNil($0) }
        m.cancel()
        XCTAssertTrue(states(of: mac).isEmpty)
        delayedWindow()
        mac.queue.sync {} // drain the late WINDOW, then any reply at the receiver
        phone.queue.sync {}
        XCTAssertFalse(reset.value, "late credit aborted a finished upload")
        XCTAssertEqual(states(of: phone).count, 1)
        XCTAssertEqual(read(tail.count, from: p), tail)
        let done = expectation(description: "upload FIN follows tail")
        p.receive(maximumLength: 1) { _, end, error in
            XCTAssertTrue(end); XCTAssertNil(error); done.fulfill()
        }
        wait(for: [done], timeout: 3)
        p.cancel()
        XCTAssertTrue(states(of: phone).isEmpty)
    }

    func testRepeatedRebindDoesNotDuplicateACompletedOldReadOrLoseSuspendedWrites() throws {
        var link = End.pair()
        let scope = MuxSession.id(for: Data(repeating: 0x19, count: 32))
        let mac = Mux(transport: link.out, isOpener: true, queue: DispatchQueue(label: "fixture.mac"), sessionID: scope, resumable: true)
        let phone = Mux(transport: link.back, isOpener: false, queue: DispatchQueue(label: "fixture.phone"), sessionID: scope, resumable: true)
        defer { mac.close(); phone.close() }
        let opened = expectation(description: "single logical stream"), held = Value<MuxStream?>(nil)
        phone.onOpen = { port, stream in XCTAssertEqual(port, MuxSession.socksPort); held.set(stream); opened.fulfill() }
        mac.start(); phone.start()
        let m = mac.open(port: MuxSession.socksPort)
        wait(for: [opened], timeout: 3)
        let p = try XCTUnwrap(held.value)
        var up = 0, down = 1_000_000
        // Send normal application traffic on the incumbent even when an accepted
        // preferred candidate has not produced a usable connection before its deadline.
        // The harness deliberately maps only close(incumbent) to an in-memory link close.
        let id = PeerID("fixture-phone")
        let wireless: Set<TransportKind> = [.bluetooth, .peerWiFi]
        var policy = SessionMachine(pairedPeers: [id], localTransports: wireless,
                                    mode: .bluetoothOnly, random: FixedClockJitter())
        _ = policy.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = policy.handle(.userConnect(id), now: 0)
        _ = policy.handle(.controlConnected(id), now: 0)
        _ = policy.handle(.peerAuthenticated(id), now: 0)
        _ = policy.handle(.received(.capabilities(CapabilityAdvert(dataTransports: wireless))), now: 0)
        let first = try XCTUnwrap(policy.pendingProposal)
        XCTAssertEqual(first.transport, .bluetooth)
        _ = policy.handle(.received(.modeDecision(ModeDecision(proposalID: first.id, accepted: true))), now: 0)
        _ = policy.handle(.dataReady(.bluetooth), now: 0)
        _ = policy.handle(.userSelectMode(.auto), now: 0)
        for cycle in 0..<6 {
            let now = Double(30 * cycle + 1)
            _ = policy.handle(.policyRecommends(.peerWiFi), now: now)
            let candidate = try XCTUnwrap(policy.pendingProposal)
            XCTAssertEqual(candidate.transport, .peerWiFi)
            _ = policy.handle(.received(.modeDecision(ModeDecision(proposalID: candidate.id, accepted: true))), now: now)
            // Reflect changing Bonjour interface evidence while an agreed
            // replacement is pending. Duplicate or filtered snapshots do not
            // restart its attempt. The active streams must carry ordered data.
            var search = PeerCandidates<Int>(configuration: .init(maximumAttempts: 1), startedAt: now)
            let advertised = PeerAdvertisement(id: 1, interfaceName: "awdl0")
            search.update([advertised], now: now)
            XCTAssertEqual(search.next(now: now), .dial(1))
            for sample in 0..<24 {
                let at = now + Double(sample) * 0.1
                let nearby = PeerAdvertisement(id: 2, interfaceName: "en0")
                switch sample % 3 {
                case 0: search.update([advertised], now: at)
                case 1: search.update([nearby, advertised], now: at)
                default: search.update([nearby], now: at)
                }
                XCTAssertEqual(search.next(now: at), .wait(until: now + 6))
                XCTAssertEqual(policy.active, .bluetooth)
                XCTAssertEqual(policy.candidate, .peerWiFi)
                let outbound = bytes(up, count: 257), inbound = bytes(down, count: 193)
                send(outbound, m); send(inbound, p)
                XCTAssertEqual(read(outbound.count, from: p), outbound)
                XCTAssertEqual(read(inbound.count, from: m), inbound)
                XCTAssertFalse(mac.isSuspended); XCTAssertFalse(phone.isSuspended)
                up += 257; down += 193
            }

            let effects: [SessionEffect]
            if cycle.isMultiple(of: 2) {
                // A pending connection yielded no positive peer path evidence.
                // The path gate has already rejected it; no bytes use that link.
                search.failed(1, PeerCandidateFailure(rejectedPath: .unknown), now: now + 3)
                XCTAssertEqual(search.next(now: now + 3), .exhausted(.attempts))
                effects = policy.handle(.dataFailed(.peerWiFi), now: now + 3)
            } else {
                effects = policy.handle(.tick, now: now + 20)
            }
            if effects.contains(.closeData(.bluetooth)) { link.out.signalFailure(); link.back.signalFailure() }
            XCTAssertEqual(effects, cycle.isMultiple(of: 2) ? [] : [.closeData(.peerWiFi)])
            XCTAssertEqual(policy.active, .bluetooth)
            XCTAssertNil(policy.candidate)
            let steady = bytes(up, count: 4_120)
            send(steady, m); XCTAssertEqual(read(steady.count, from: p), steady); up += 4_120
            // One legitimate old data read becomes deliverable but will be delayed past the rebind.
            phone.queue.sync {}
            link.back.holdReads()
            let crossing = bytes(up, count: 997)
            send(crossing, m); mac.queue.sync {}
            let stale = try XCTUnwrap(link.back.pendingOldRead())
            // Both ends observe the physical interruption; only these data ends are replaced.
            link.out.signalFailure(); link.back.signalFailure()
            mac.queue.sync {}; phone.queue.sync {}
            XCTAssertTrue(mac.isSuspended); XCTAssertTrue(phone.isSuspended)
            let bufferedUp = bytes(up + 997, count: 1_127), bufferedDown = bytes(down, count: 2_637)
            send(bufferedUp, m); send(bufferedDown, p)
            // Follow the application's iPhone-first positions exchange. Use the real bridge
            // and encode/decode offsets in BOTH directions before attaching the phone mux.
            let phonePositions = try transmitted(states(of: phone))
            let replacement = End.pair()
            let announced = expectation(description: "Mac positions"), returned = Value<[MuxStreamState]>([])
            mac.resume(on: replacement.out, peerStreams: phonePositions) { reply in returned.set(reply); announced.fulfill() }
            wait(for: [announced], timeout: 3)
            phone.resume(on: replacement.back, peerStreams: try transmitted(returned.value))
            mac.queue.sync {}; phone.queue.sync {}
            stale()
            mac.queue.sync {}; phone.queue.sync {}
            let combined = crossing + bufferedUp
            XCTAssertEqual(read(combined.count, from: p), combined)
            XCTAssertEqual(read(bufferedDown.count, from: m), bufferedDown)
            XCTAssertFalse(mac.isSuspended); XCTAssertFalse(phone.isSuspended)
            up += 997 + 1_127; down += 2_637
            link = replacement
        }
        // A visible sentinel catches a duplicate at the end as well as between cutovers.
        let sentinel = bytes(up, count: 1); send(sentinel, m)
        XCTAssertEqual(read(4, from: p), sentinel)
        let downSentinel = bytes(down, count: 1); send(downSentinel, p)
        XCTAssertEqual(read(4, from: m), downSentinel)
    }
}
