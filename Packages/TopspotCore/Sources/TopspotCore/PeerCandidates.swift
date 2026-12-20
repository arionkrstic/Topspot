import Foundation

/// Where a Bonjour result carrying the session's discovery tag was seen.
public enum PeerCandidateScope: Int, Comparable, Sendable {
    /// On an interface the classifier calls peer-to-peer (`awdl*`, `llw*`). The dialer
    /// pins the connection to that interface.
    case peerInterface = 0
    /// The result reported no interface. Dialed last, unpinned; the path check after
    /// connect decides.
    case unscoped = 1

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The scope for a result seen on `interfaceName`, or nil when the interface must
    /// never carry a peer link (infrastructure Wi-Fi, Ethernet, cellular, Personal
    /// Hotspot, loopback, tunnels and anything unrecognised).
    public static func of(interfaceName: String?) -> PeerCandidateScope? {
        guard let interfaceName else { return .unscoped }
        return PathClassifier.excludedFromPeerLink(interfaceName: interfaceName) ? nil : .peerInterface
    }
}

/// One advertised dial target: an endpoint on one interface.
public struct PeerAdvertisement<ID: Hashable>: Hashable {
    public var id: ID
    public var interfaceName: String?

    public init(id: ID, interfaceName: String?) {
        self.id = id
        self.interfaceName = interfaceName
    }
}

/// Why one dial attempt ended without a bound link.
public enum PeerCandidateFailure: String, CaseIterable, Sendable {
    /// The bound Noise handshake failed: not the paired device, session or transport.
    /// Permanent for this candidate.
    case handshakeFailed
    /// The connection came up on a path that is not peer-to-peer. Permanent for this
    /// candidate.
    case wrongPath
    /// The gate had no positive route evidence. The socket is rejected immediately;
    /// a still-advertised candidate can use its existing bounded retry on a fresh socket.
    case unverifiedPath
    /// The connection failed, was refused or was closed before the handshake ended.
    /// The real peer does this too (busy, link not up yet), so it may be retried.
    case connectionFailed
    /// No bound link within the attempt timeout. May be retried.
    case timedOut

    /// Recovery decision for a connection the path gate has already closed.
    public init(rejectedPath: ObservedPath) {
        self = rejectedPath == .unknown ? .unverifiedPath : .wrongPath
    }

    public var isPermanent: Bool { self == .handshakeFailed || self == .wrongPath }
}

public enum PeerCandidateExhaustion: String, Sendable {
    /// The browser failed and no previously started connection remains.
    case discoveryUnavailable
    case deadline
    case attempts
}

public enum PeerCandidateDecision<ID: Hashable>: Equatable {
    /// Open a connection to this candidate now.
    case dial(ID)
    /// This attempt ran past its timeout and was recorded as failed: cancel it.
    case abandon(ID)
    /// Nothing to do until this time, or until advertisements or an attempt change.
    case wait(until: TimeInterval)
    /// Give up: cancel every attempt and report the data link as failed.
    case exhausted(PeerCandidateExhaustion)
    /// A candidate completed the bound handshake.
    case bound(ID)
}

public struct PeerCandidateConfiguration: Equatable, Sendable {
    /// Total dials across all candidates for one arm.
    public var maximumAttempts: Int
    /// Dials of one candidate; only retryable failures use more than one.
    public var attemptsPerCandidate: Int
    /// Attempts in flight at once, so one silent impostor cannot hold up the real peer.
    public var maximumConcurrent: Int
    /// From dial to bound handshake. The Mac sends handshake message 1 as soon as the
    /// path is accepted, so the real peer finishes well inside this.
    public var attemptTimeout: TimeInterval
    /// From start; past it the dialer gives up even if candidates remain.
    public var deadline: TimeInterval
    /// Pause before dialing a candidate again after a retryable failure.
    public var retryDelay: TimeInterval
    /// Live candidates kept; later advertisements are ignored while full.
    public var maximumTracked: Int
    /// Rejected candidates remembered so a re-advertisement is not dialed again.
    public var maximumRemembered: Int

    public init(maximumAttempts: Int = 8, attemptsPerCandidate: Int = 2, maximumConcurrent: Int = 2,
                attemptTimeout: TimeInterval = 6, deadline: TimeInterval = 30, retryDelay: TimeInterval = 1,
                maximumTracked: Int = 16, maximumRemembered: Int = 64) {
        self.maximumAttempts = max(1, maximumAttempts)
        self.attemptsPerCandidate = max(1, attemptsPerCandidate)
        self.maximumConcurrent = max(1, maximumConcurrent)
        self.attemptTimeout = max(0, attemptTimeout)
        self.deadline = max(0, deadline)
        self.retryDelay = max(0, retryDelay)
        self.maximumTracked = max(1, maximumTracked)
        self.maximumRemembered = max(0, maximumRemembered)
    }
}

/// The iPhone's choice of which advertised peer Wi-Fi endpoint to dial next.
///
/// The discovery tag only says an advertisement belongs to this session; anyone who
/// sees it can copy it. So the dialer keeps browsing, tracks every endpoint carrying
/// the tag, and tries them in turn until one completes the bound handshake, which only
/// the paired Mac can. Order: candidates seen on a peer-to-peer interface before
/// unscoped ones, then first seen first. The tag cannot be predicted before the real
/// Mac publishes it (it is derived from the control session hash), so a copy is seen
/// no earlier than the original, except within one batch of results. Candidates on
/// any other interface are never dialed. A candidate whose handshake failed or that
/// came up on a known wrong path is not dialed again; unverified paths, connection
/// failures and timeouts are retried after `retryDelay`, up to `attemptsPerCandidate`. Everything is bounded:
/// total attempts, attempts in flight, live and remembered candidates, and a deadline.
///
/// Pure state. The adapter feeds advertisements and attempt outcomes and calls `next`
/// until it returns `.wait`, `.exhausted` or `.bound`.
public struct PeerCandidates<ID: Hashable> {
    private struct Entry {
        let id: ID
        var scope: PeerCandidateScope
        let order: Int
        var attempts = 0
        var advertised = true
        var inFlightSince: TimeInterval?
        var retryAt: TimeInterval?
    }

    private struct RetryMemory {
        let attempts: Int
        let retryAt: TimeInterval
    }

    public let configuration: PeerCandidateConfiguration
    public let startedAt: TimeInterval
    public private(set) var attemptsMade = 0
    /// Failures recorded so far, for traces. No endpoint details.
    public private(set) var failureCounts: [PeerCandidateFailure: Int] = [:]
    private var entries: [ID: Entry] = [:]
    // Dormant targets that were actually dialed, bounded by maximumAttempts.
    // Withdrawal must not reset their backoff or occupy a live advertisement slot.
    private var dormantRetries: [ID: RetryMemory] = [:]
    private var rejected: [ID] = []
    private var rejectedSet: Set<ID> = []
    private var nextOrder = 0
    /// `.bound` or `.exhausted` once the search is over; `next` then returns it for good.
    private var outcome: PeerCandidateDecision<ID>?

    public init(configuration: PeerCandidateConfiguration = PeerCandidateConfiguration(), startedAt now: TimeInterval) {
        self.configuration = configuration
        startedAt = now
    }

    private var discoveryEnded = false

    /// Terminal for this browser only. Connections already dialing still get their
    /// normal handshake and timeout; no stale result may start a new connection.
    public mutating func discoveryFailed() {
        guard outcome == nil, !discoveryEnded else { return }
        discoveryEnded = true
        dormantRetries.removeAll()
        entries = entries.filter { $0.value.inFlightSince != nil }
        for id in entries.keys { entries[id]?.advertised = false }
    }

    public var deadlineTime: TimeInterval { startedAt + configuration.deadline }

    /// Attempts in flight, oldest dial first.
    public var inFlight: [ID] {
        entries.values.filter { $0.inFlightSince != nil }
            .sorted { ($0.inFlightSince!, $0.order) < ($1.inFlightSince!, $1.order) }
            .map(\.id)
    }

    public var isFinished: Bool { outcome != nil }

    /// Live candidates, in the order they would be dialed (ignoring retry delays).
    public var tracked: [ID] {
        entries.values.sorted(by: Self.precedes).map(\.id)
    }

    public func isRejected(_ id: ID) -> Bool { rejectedSet.contains(id) }

    /// Replaces the set of currently advertised targets carrying the session's tag.
    /// Targets on interfaces that must never carry the link are ignored. A target no
    /// longer advertised is dropped unless an attempt to it is in flight.
    public mutating func update(_ advertisements: [PeerAdvertisement<ID>], now: TimeInterval) {
        guard outcome == nil, !discoveryEnded else { return }
        var current: [ID: PeerCandidateScope] = [:]
        var arrival: [ID] = []
        for advertisement in advertisements {
            guard let scope = PeerCandidateScope.of(interfaceName: advertisement.interfaceName) else { continue }
            let known = current[advertisement.id]
            if known == nil { arrival.append(advertisement.id) }
            current[advertisement.id] = min(known ?? scope, scope)
        }
        for (id, var entry) in entries where current[id] == nil {
            entry.advertised = false
            if entry.inFlightSince == nil {
                entries[id] = nil
                rememberDormantRetry(entry)
            } else {
                entries[id] = entry
            }
        }
        for id in arrival where !rejectedSet.contains(id) {
            let scope = current[id]!
            if var entry = entries[id] {
                entry.advertised = true
                entry.scope = min(entry.scope, scope)
                entries[id] = entry
            } else if entries.count < configuration.maximumTracked {
                let retry = dormantRetries.removeValue(forKey: id)
                entries[id] = Entry(id: id, scope: scope, order: nextOrder,
                                    attempts: retry?.attempts ?? 0, retryAt: retry?.retryAt)
                nextOrder += 1
            }
        }
    }

    /// The next step. Call repeatedly until it returns `.wait`, `.exhausted` or `.bound`.
    public mutating func next(now: TimeInterval) -> PeerCandidateDecision<ID> {
        if let outcome { return outcome }
        if let late = entries.values
            .filter({ $0.inFlightSince.map { now >= $0 + configuration.attemptTimeout } ?? false })
            .min(by: Self.precedes) {
            record(late.id, .timedOut, now: now)
            return .abandon(late.id)
        }
        if now >= deadlineTime { return finish(.exhausted(.deadline)) }
        let flying = entries.values.lazy.filter { $0.inFlightSince != nil }.count
        if discoveryEnded, flying == 0 { return finish(.exhausted(.discoveryUnavailable)) }
        let canStart = !discoveryEnded && flying < configuration.maximumConcurrent && attemptsMade < configuration.maximumAttempts
        if canStart,
           var pick = entries.values.filter({ isEligible($0, now: now) }).min(by: Self.precedes) {
            (pick.inFlightSince, pick.attempts, pick.retryAt) = (now, pick.attempts + 1, nil)
            entries[pick.id] = pick
            attemptsMade += 1
            return .dial(pick.id)
        }
        if attemptsMade >= configuration.maximumAttempts, flying == 0 { return finish(.exhausted(.attempts)) }
        var wake = deadlineTime
        for entry in entries.values {
            if let since = entry.inFlightSince { wake = min(wake, since + configuration.attemptTimeout) }
            // A busy or spent dialer cannot act on a retry timer. Completion and
            // timeout already evaluate again when a slot actually opens.
            if canStart, let retryAt = entry.retryAt, retryAt > now, entry.advertised { wake = min(wake, retryAt) }
        }
        return .wait(until: wake)
    }

    /// An attempt ended without a bound link. Reports for a candidate with no attempt in
    /// flight (already abandoned, or stale) are ignored.
    public mutating func failed(_ id: ID, _ failure: PeerCandidateFailure, now: TimeInterval) {
        guard outcome == nil, entries[id]?.inFlightSince != nil else { return }
        record(id, failure, now: now)
    }

    /// A candidate completed the bound handshake. Returns the other attempts still in
    /// flight, which the adapter cancels. Ignored unless that candidate is in flight.
    /// For an asynchronous ready callback, use the clock-aware overload below.
    @discardableResult
    public mutating func succeeded(_ id: ID) -> [ID] {
        guard outcome == nil, entries[id]?.inFlightSince != nil else { return [] }
        let others = inFlight.filter { $0 != id }
        outcome = .bound(id)
        for other in others { entries[other]?.inFlightSince = nil }
        entries[id]?.inFlightSince = nil
        return others
    }

    /// At adapter handoff, the callback's observed time wins over the order in which
    /// the queue delivered ready and the scheduled wake. If false, retire this socket
    /// and call `next(now:)` for the existing timeout/retry/exhaustion decisions.
    public mutating func succeeded(_ id: ID, now: TimeInterval) -> Bool {
        guard outcome == nil, let since = entries[id]?.inFlightSince,
              now < deadlineTime, now < since + configuration.attemptTimeout else { return false }
        succeeded(id)
        return true
    }

    private mutating func finish(_ decision: PeerCandidateDecision<ID>) -> PeerCandidateDecision<ID> {
        outcome = decision
        return decision
    }

    private mutating func record(_ id: ID, _ failure: PeerCandidateFailure, now: TimeInterval) {
        guard var entry = entries[id] else { return }
        failureCounts[failure, default: 0] += 1
        if failure.isPermanent || entry.attempts >= configuration.attemptsPerCandidate { return reject(id) }
        (entry.inFlightSince, entry.retryAt) = (nil, now + configuration.retryDelay)
        if entry.advertised {
            entries[id] = entry
        } else {
            entries[id] = nil
            rememberDormantRetry(entry)
        }
    }

    private mutating func rememberDormantRetry(_ entry: Entry) {
        guard !discoveryEnded, let retryAt = entry.retryAt else { return }
        dormantRetries[entry.id] = RetryMemory(attempts: entry.attempts, retryAt: retryAt)
    }

    private mutating func reject(_ id: ID) {
        entries[id] = nil
        guard configuration.maximumRemembered > 0, rejectedSet.insert(id).inserted else { return }
        rejected.append(id)
        while rejected.count > configuration.maximumRemembered { rejectedSet.remove(rejected.removeFirst()) }
    }

    private func isEligible(_ entry: Entry, now: TimeInterval) -> Bool {
        entry.advertised && entry.inFlightSince == nil && entry.attempts < configuration.attemptsPerCandidate
            && (entry.retryAt.map { now >= $0 } ?? true)
    }

    private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        (lhs.scope.rawValue, lhs.order) < (rhs.scope.rawValue, rhs.order)
    }
}
