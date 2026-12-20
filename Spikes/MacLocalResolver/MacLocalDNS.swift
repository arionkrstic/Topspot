import Foundation
#if canImport(TopspotCore)
import TopspotCore
#endif

/// Experimental Mac-side application boundary, not a system DNS proxy or an NE provider.
/// No names, routes, listeners, or resolver settings are registered here.
@MainActor
final class MacLocalDNS {
    enum Transport: Sendable { case udp, tcp }
    enum Failure: Error, Equatable {
        case malformed, preserveExistingScope, notCurrent, busy, expired, relayUnavailable, unattributed, badAnswer
    }
    enum Disposition: Equatable { case eligible, preserveExistingScope, malformed }
    enum ResultKind: Equatable { case locallyTruncated, headerRCode(UInt8) }
    struct Receipt {
        let payload: Data
        /// A DNS protocol result from the configured backend, not route or cellular evidence.
        let kind: ResultKind
        let requestBytes: Int
        let responseBytes: Int
    }
    struct Request: Sendable {
        let generation: UUID
        let exchange: UUID
        /// The backend must enforce this deadline on its socket operation.
        let deadline: ContinuousClock.Instant
        /// A DNS message prepared on the Mac; no TCP length or socket-layer header.
        let wire: Data
    }
    struct Reply: Sendable {
        let generation: UUID
        let exchange: UUID
        let wire: Data
    }
    typealias Exchange = @MainActor (Request) async throws -> Reply
    typealias IsCurrent = @MainActor (UUID) -> Bool

    private let generation: UUID
    private let policy: RelayDNSPolicy
    private let isCurrent: IsCurrent
    private let relay: Exchange
    private let now: @MainActor () -> ContinuousClock.Instant
    private let cancelRelay: @MainActor () -> Void
    private var inFlight = 0
    private var stopped = false

    /// The single owned backend must already be bound to the same authenticated relay.
    /// Neither this boundary nor its failure branches invoke an OS lookup, another
    /// backend, or a plaintext DNS connection. Correlation here is not authentication.
    init(generation: UUID, policy: RelayDNSPolicy, isCurrent: @escaping IsCurrent,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         cancelRelay: @escaping @MainActor () -> Void, relay: @escaping Exchange) {
        self.generation = generation
        self.policy = policy
        self.isCurrent = isCurrent
        self.now = now
        self.cancelRelay = cancelRelay
        self.relay = relay
    }

    /// Boundary for any future selection layer: protected, unqualified, unsupported and
    /// out-of-scope requests must remain with the existing scoped system resolver.
    /// No route ownership or kernel selection is inferred from this method.
    func disposition(for wire: Data) -> Disposition {
        do { _ = try policy.prepare(wire); return .eligible }
        catch RelayDNSPolicy.Failure.forbidden { return .preserveExistingScope }
        catch { return .malformed }
    }

    func retire() {
        guard !stopped else { return }; stopped = true
        cancelRelay()
    }

    func answer(_ wire: Data, transport: Transport) async throws -> Receipt {
        let query: RelayDNSQuery
        do { query = try policy.prepare(wire) }
        catch RelayDNSPolicy.Failure.forbidden { throw Failure.preserveExistingScope }
        catch { throw Failure.malformed }

        try Task.checkCancellation()
        guard !stopped, isCurrent(generation) else { throw Failure.notCurrent }
        guard inFlight < 8 else { throw Failure.busy }
        inFlight += 1
        defer { inFlight -= 1 }

        let request = Request(generation: generation, exchange: UUID(), deadline: now().advanced(by: .seconds(8)), wire: query.body)
        let reply: Reply
        do { reply = try await relay(request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.relayUnavailable }
        try Task.checkCancellation()
        guard !stopped, isCurrent(generation) else { throw Failure.notCurrent }
        guard now() < request.deadline else { throw Failure.expired }
        guard reply.generation == request.generation, reply.exchange == request.exchange else { throw Failure.unattributed }
        let payload: Data
        do { payload = try query.answer(reply.wire, forTCP: transport == .tcp) }
        catch { throw Failure.badAnswer }
        let bytes = Array(payload.prefix(4))
        // Extended EDNS errors are not inferred from the four-bit header code.
        let kind: ResultKind = (bytes[2] & 2) != 0 ? .locallyTruncated : .headerRCode(bytes[3] & 0x0f)
        return Receipt(payload: payload, kind: kind, requestBytes: request.wire.count, responseBytes: payload.count)
    }
}

/// RFC 1035 client-facing TCP length framing. One instance per admitted stream.
/// Bounded ingress must come from a separate connection owner; a framing error retires
/// the stream. This layer never retries via the host's default route.
struct MacDNSTCPInput {
    enum Failure: Error, Equatable { case length, batch, incomplete, closed }
    static let maxReadBytes = 8192
    private static let maxQueryBytes = 4096
    private static let maxBatch = 8
    private var prefix: [UInt8] = []
    private var pending = Data()
    private var expected: Int?
    private var closed = false

    mutating func feed(_ chunk: Data) throws -> [Data] {
        guard !closed else { throw Failure.closed }
        do {
            guard chunk.count <= Self.maxReadBytes else { throw Failure.batch }
            var frames: [Data] = []
            for byte in chunk {
                if let length = expected {
                    pending.append(byte)
                    if pending.count == length {
                        guard frames.count < Self.maxBatch else { throw Failure.batch }
                        frames.append(pending)
                        pending = Data()
                        expected = nil
                    }
                } else {
                    prefix.append(byte)
                    if prefix.count == 2 {
                        let length = (Int(prefix[0]) << 8) | Int(prefix[1])
                        guard (17...Self.maxQueryBytes).contains(length) else { throw Failure.length }
                        expected = length
                        prefix.removeAll(keepingCapacity: true)
                    }
                }
            }
            return frames
        } catch {
            clear()
            throw error
        }
    }

    mutating func finish() throws {
        guard !closed else { throw Failure.closed }
        let complete = expected == nil && prefix.isEmpty
        clear()
        guard complete else { throw Failure.incomplete }
    }

    private mutating func clear() {
        closed = true
        prefix = []
        pending = Data()
        expected = nil
    }

    static func frame(_ dnsReply: Data) throws -> Data {
        guard (17...65535).contains(dnsReply.count) else { throw Failure.length }
        let n = dnsReply.count
        var result = Data([UInt8(n >> 8), UInt8(truncatingIfNeeded: n)])
        result.append(dnsReply)
        return result
    }
}
