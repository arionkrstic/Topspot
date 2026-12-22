#if canImport(Network)
import Foundation
import Network
import TopspotCore
import TopspotSecurity

/// Peer-to-peer Wi-Fi data links on Network.framework. The Mac listens and the iPhone
/// dials, as in the inherited `WirelessListener`/`WirelessDialer`. Both ends opt in to
/// peer-to-peer interfaces and prohibit every interface that must never carry Topspot
/// data, then check the path actually used with `PathClassifier` and refuse anything
/// that is not a peer link (shared Wi-Fi, Personal Hotspot, a tunnel). The dialer tries
/// every advertisement carrying the session's tag until one completes the bound
/// handshake (`PeerCandidates`); the listener holds a few handshakes at once and binds
/// the first that completes. Every byte after the bound handshake is sealed by
/// `SecureStreamSession`. "Bound" and `.ready` mean ready in the session's sense: on the
/// iPhone (the responder) only after the Mac's key confirmation opened (S1.4), so a
/// replayed handshake message 1 never binds. What each setting does and what stays a
/// runtime check is in docs/LINKS.md.
///
/// Status: written against the public Network API (iOS 17, macOS 14); not yet compiled
/// on an Apple SDK, including the S1.4 changes (ready deadline, USB pending handshakes)
/// and the P2.3 restructuring (`PendingLinks`, `HandshakeListener`; docs/SIMPLIFY.md).
public enum TopspotBonjour {
    public static let serviceType = "_topspot._tcp"
    public static let tagKey = "t"

    /// Interface types the peer link never uses: cellular (data never rides the
    /// cellular interface on the link itself), loopback, wired Ethernet (including the
    /// cable's network) and `.other`, which is how utun/ipsec VPN and Topspot's own
    /// system-routing tunnels appear. Assumption to verify on devices (docs/LINKS.md
    /// trial LT1): `awdl0`/`llw0` report `.wifi`, not `.other`. If they report `.other`,
    /// drop `.other` here and rely on the per-interface prohibition and the path check.
    public static let prohibitedInterfaceTypes: [NWInterface.InterfaceType] = [.cellular, .loopback, .wiredEthernet, .other]

    /// - Parameters:
    ///   - interfaces: interfaces present now that must never carry the link (infrastructure
    ///     Wi-Fi and Ethernet, tunnels, cellular, Personal Hotspot), from `NonPeerInterfaces`.
    ///     The public API has no interface type for infrastructure Wi-Fi as distinct from
    ///     AWDL, so infrastructure Wi-Fi is kept out by instance.
    ///   - interface: pins a dial to the peer interface its advertisement was seen on.
    public static func parameters(prohibiting interfaces: [NWInterface] = [], requiring interface: NWInterface? = nil) -> NWParameters {
        let parameters = tcpParameters(keepaliveIdle: 10)
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = prohibitedInterfaceTypes
        // The Mac marks a network it reaches through Personal Hotspot as expensive.
        parameters.prohibitExpensivePaths = true
        if !interfaces.isEmpty { parameters.prohibitedInterfaces = interfaces }
        if let interface { parameters.requiredInterface = interface }
        return parameters
    }
}

/// TCP with no TLS (the bound handshake authenticates every link) and no Nagle delay.
private func tcpParameters(keepaliveIdle: Int? = nil) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    if let keepaliveIdle {
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepaliveIdle
    }
    return NWParameters(tls: nil, tcp: tcp)
}

/// Reads, once, the interfaces present now that must never carry the peer link, by name
/// through `PathClassifier.excludedFromPeerLink`. An interface that appears later (a VPN
/// connecting) is not in the list; `.other` and the path check cover it. The monitor is
/// cancelled on its first answer or after `timeout`, so it never keeps running.
enum NonPeerInterfaces {
    static func read(queue: DispatchQueue, timeout: TimeInterval = 1, completion: @escaping ([NWInterface]) -> Void) {
        let monitor = NWPathMonitor()
        var finished = false
        let finish: ([NWInterface]) -> Void = { interfaces in
            guard !finished else { return }
            finished = true
            monitor.pathUpdateHandler = nil
            monitor.cancel()
            completion(interfaces)
        }
        monitor.pathUpdateHandler = { path in
            finish(path.availableInterfaces.filter { PathClassifier.excludedFromPeerLink(interfaceName: $0.name) })
        }
        monitor.start(queue: queue)
        // Without an answer, go on with the type prohibitions and the path check alone.
        queue.asyncAfter(deadline: .now() + timeout) { finish([]) }
    }
}

extension PeerCandidateFailure {
    /// A link that closed before binding: a cryptographic failure (including a missing or
    /// wrong key confirmation) means the peer is not the paired device for this session
    /// and transport; a network error or a plain close may be the real peer refusing while
    /// busy; a missed ready deadline counts as a timeout.
    init(closedWith error: Error?) {
        if let error = error as? DataLinkError, error == .readyTimedOut {
            self = .timedOut
        } else if let error, !(error is NWError) {
            self = .handshakeFailed
        } else {
            self = .connectionFailed
        }
    }
}

public enum PeerWiFiLinkEvent {
    case ready
    case pathRejected(ObservedPath)
    case data(Data)
    case closed(Error?)
}

/// One authenticated, encrypted stream over an `NWConnection`.
///
/// `.ready` follows `SecureStreamSession.isEstablished` on both ends: the Mac (initiator)
/// reports it once handshake message 2 verifies, and its key confirmation is written
/// before anything the app sends; the iPhone (responder) reports it only once that
/// confirmation opens as the first record. Records that arrived in the same read follow
/// `.ready` as `.data`, after the owner has had the chance to replace `onEvent`.
///
/// A link not ready by its deadline closes with `.closed(DataLinkError.readyTimedOut)`.
/// The deadline is the session's `readyDeadline` if the caller set one, otherwise
/// `readyTimeout` after `start()` or `adoptOpenConnection()`; `nil` for both means no bound.
///
/// Power (worker BC, docs/EFFICIENCY.md "Network adapters"): the bytes on the wire and their
/// order are exactly the session's output, but they reach the connection in fewer calls. Reads
/// wait for a whole frame (N1) and records sealed while a write is still with the stack go out
/// together in the next write (N2). Every method runs on `queue`, as every caller does now.
public final class SecureConnection {
    /// Long enough for a TCP connect, the path check and three handshake legs on a slow
    /// peer link; owners with tighter slots (`PeerWiFiListener`, `USBDataListener`,
    /// `PeerCandidates`) end attempts sooner themselves.
    public static let defaultReadyTimeout: TimeInterval = 10

    public let connection: NWConnection
    public var onEvent: ((PeerWiFiLinkEvent) -> Void)?
    private var session: SecureStreamSession
    private let queue: DispatchQueue
    private var announcedReady = false
    private var stopped = false
    private var heldBrowser: NWBrowser?
    private let expected: TransportKind
    private let readyTimeout: TimeInterval?
    private let clock: () -> TimeInterval
    private var deadlineTimer: DispatchWorkItem?
    /// N1: body bytes of the current frame not yet read, and the first byte of a split length.
    private var frameLeft = 0
    private var splitLength: UInt8?
    /// N2: writes whose `.contentProcessed` has not run, and app sends sealed since the last write.
    private var writesInFlight = 0
    private var waiting = (sends: 0, bytes: 0)
    /// N2: sealed bytes held behind a write go out at this many plaintext bytes even before it
    /// completes, so a bulk transfer keeps the stack fed and one write stays small.
    static let batchLimit = 64 * 1024

    /// - Parameters:
    ///   - readyTimeout: how long, from `start()` or `adoptOpenConnection()`, this end may
    ///     wait to become ready, unless `session.readyDeadline` is already set.
    ///   - clock: monotonic seconds; the same clock as any `readyDeadline` the caller set.
    public init(connection: NWConnection, session: SecureStreamSession, queue: DispatchQueue,
                readyTimeout: TimeInterval? = SecureConnection.defaultReadyTimeout,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.connection = connection
        self.session = session
        self.queue = queue
        self.readyTimeout = readyTimeout
        self.clock = clock
        expected = session.transport
    }

    /// Ready for records, as reported by `.ready`.
    public var isReady: Bool { !stopped && session.isEstablished }

    /// T1.4: the path class the path check accepted, nil before `.ready` (and always nil for
    /// `adoptOpenConnection()`, which has no path to classify). A class only, never an
    /// interface name or address, so it may go to the trace as `pathAccepted`.
    public private(set) var acceptedPath: ObservedPath?

    public func start() {
        guard !stopped else { return }
        armDeadline()
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.pathReady() } else { self?.stateChanged(state) }
        }
        if expected == .peerWiFi {
            connection.pathUpdateHandler = { [weak self] path in
                // Before the first .ready, the path may still be forming.
                guard let self, self.acceptedPath != nil else { return }
                _ = self.acceptPath(path)
            }
        }
        connection.start(queue: queue)
    }

    /// For a connection that is already open and has no meaningful path to classify,
    /// such as the Mac's usbmuxd socket (`USBMux.connect`). Authentication still comes
    /// from the bound handshake.
    public func adoptOpenConnection() {
        guard !stopped else { return }
        armDeadline()
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        flush()
        receive()
    }

    public func send(_ bytes: Data) {
        guard mayUseCurrentPath() else { return }
        do {
            try session.send(bytes)
        } catch {
            return close(error)
        }
        waiting = (waiting.sends + 1, waiting.bytes + bytes.count)
        if writesInFlight == 0 || waiting.bytes >= Self.batchLimit { flush() }
    }

    public func close(_ error: Error? = nil) {
        guard !stopped else { return }
        // Preserve ordinary close's drain, provided the current path is still allowed.
        if waiting.sends > 0 { flush() }
        finish(.closed(error), stopping: connection.cancel)
    }

    /// Ends the connection without reporting an event: for an attempt the caller gave up.
    public func cancel() { finish(nil, stopping: connection.cancel) }

    /// Keeps the originating peer browser alive (handlers cleared) until this link
    /// finishes or deallocates; a stopped link cancels the browser at once.
    func holdDiscovery(_ browser: NWBrowser) {
        browser.browseResultsChangedHandler = nil
        browser.stateUpdateHandler = nil
        guard !stopped else {
            browser.cancel()
            return
        }
        guard heldBrowser !== browser else { return }
        let previous = heldBrowser
        heldBrowser = browser
        previous?.cancel()
    }

    private func releaseDiscovery() {
        let browser = heldBrowser
        heldBrowser = nil
        browser?.cancel()
    }

    deinit { releaseDiscovery() }

    private func armDeadline() {
        guard !session.isEstablished, !session.hasFailed, deadlineTimer == nil else { return }
        if session.readyDeadline == nil, let readyTimeout { session.readyDeadline = clock() + readyTimeout }
        guard let deadline = session.readyDeadline else { return }
        let item = DispatchWorkItem { [weak self] in self?.deadlinePassed() }
        deadlineTimer = item
        queue.asyncAfter(deadline: .now() + max(0, deadline - clock()), execute: item)
    }

    private func disarmDeadline() {
        deadlineTimer?.cancel()
        deadlineTimer = nil
    }

    private func deadlinePassed() {
        deadlineTimer = nil
        guard !stopped, !session.isEstablished, !session.hasFailed else { return }
        do {
            try session.enforceDeadline(now: clock())
        } catch {
            return close(error)
        }
        // The timer fired early by `clock`'s reckoning: wait out the rest.
        armDeadline()
    }

    /// The ends `start()` and `adoptOpenConnection()` share; `.ready` matters only to `start()`.
    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .failed(let error): close(error)
        case .cancelled: finish(.closed(nil))
        default: break
        }
    }

    /// Mark the connection stopped before the owner or the stack can call back into it.
    private func finish(_ event: PeerWiFiLinkEvent?, stopping: () -> Void = {}) {
        guard !stopped else { return }
        stopped = true
        disarmDeadline()
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        waiting = (0, 0)
        _ = session.takeOutput()
        let report = onEvent
        onEvent = nil
        stopping()
        releaseDiscovery()
        if let event { report?(event) }
    }

    /// Start I/O once; a later .ready still rechecks the path without rearming reads.
    private func pathReady() {
        let first = acceptedPath == nil
        guard acceptPath(connection.currentPath), first else { return }
        flush()
        receive()
    }

    /// A path update callback can be queued behind an app send or a Network.framework
    /// completion. Check the actual current peer path at I/O boundaries as well.
    private func mayUseCurrentPath() -> Bool {
        guard !stopped else { return false }
        // USB (including adopted usbmuxd) retains its initial path rules.
        return expected != .peerWiFi || acceptedPath == nil || acceptPath(connection.currentPath)
    }

    private func acceptPath(_ path: NWPath?) -> Bool {
        guard !stopped else { return false }
        let observed: ObservedPath
        if expected == .peerWiFi, path?.status != .satisfied {
            observed = .unknown
        } else {
            let names = path?.availableInterfaces.map(\.name) ?? []
            let endpoints = [path?.localEndpoint, path?.remoteEndpoint]
            observed = PathClassifier.classify(interfaceNames: names, addresses: endpoints.compactMap(Self.ipv4),
                                               scopedInterfaceNames: endpoints.compactMap(Self.scope))
        }
        guard PathClassifier.accepts(observed, for: expected) else {
            // Not ordinary close(): discard the held write instead of submitting it here.
            acceptedPath = nil
            finish(.pathRejected(observed), stopping: connection.forceCancel)
            return false
        }
        acceptedPath = observed
        return true
    }

    /// Hands everything the session has sealed to the connection in one write, in order.
    private func flush() {
        guard !stopped else { return }
        waiting = (0, 0)
        let bytes = session.takeOutput()
        guard !bytes.isEmpty, mayUseCurrentPath() else { return }
        writesInFlight += 1
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self, !self.stopped else { return }
            self.writesInFlight -= 1
            if let error { return self.close(error) }
            if self.writesInFlight == 0, self.waiting.sends > 0 { self.flush() }
        })
    }

    /// N1: every frame, handshake message or sealed record, is `[length:2][body]`. A read waits
    /// for the rest of the current frame, or at a frame boundary for a whole length prefix, so a
    /// record usually arrives in one read (one wake, opened without a reassembly copy) instead of
    /// one per segment. Each length prefix still reaches the session in the read that completes
    /// it, so an oversized or short frame fails as soon as before.
    private func receive() {
        guard mayUseCurrentPath() else { return }
        let minimum = frameLeft > 0 ? frameLeft : (splitLength == nil ? 2 : 1)
        connection.receive(minimumIncompleteLength: minimum, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, self.mayUseCurrentPath() else { return }
            if let data, !data.isEmpty {
                self.track(data)
                do {
                    // Past the deadline, bytes that arrive before the timer runs still fail.
                    let records = try self.session.receive(data, now: self.clock())
                    // Handshake output must precede `.ready`. Once ready, reads must not
                    // break the send-side batch waiting for a write completion.
                    if !self.announcedReady { self.flush() }
                    guard !self.stopped else { return }
                    if self.session.isEstablished, !self.announcedReady {
                        self.announcedReady = true
                        self.disarmDeadline()
                        self.onEvent?(.ready)
                    }
                    for record in records { self.onEvent?(.data(record)) }
                } catch {
                    self.close(error)
                    return
                }
            }
            if let error { return self.close(error) }
            if complete { return self.close() }
            self.receive()
        }
    }

    /// Follows the frame boundaries in `bytes` for the next read's minimum (N1).
    private func track(_ bytes: Data) {
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if frameLeft > 0 {
                let step = min(frameLeft, bytes.endIndex - index)
                frameLeft -= step
                index += step
            } else {
                if let high = splitLength {
                    frameLeft = Int(high) << 8 | Int(bytes[index])
                    splitLength = nil
                } else {
                    splitLength = bytes[index]
                }
                index += 1
            }
        }
    }

    private static func ipv4(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint, case .ipv4(let address) = host else { return nil }
        return address.rawValue.map(String.init).joined(separator: ".")
    }

    /// The interface an address is scoped to, such as awdl0 in fe80::1%awdl0.
    private static func scope(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return address.interface?.name
        case .ipv6(let address): return address.interface?.name
        default: return nil
        }
    }
}

/// Bound-handshake attempts in flight, for the listeners and the dialer. Each attempt
/// ends once, through `ended`, while it is still held: `.ready`, or a failure (path
/// rejected, closed, or not ready within `timeout` when one is given). An attempt
/// cancelled first reports nothing.
final class PendingLinks<Key: Hashable> {
    enum End {
        case ready
        case failed(PeerCandidateFailure, ObservedPath?)
    }

    private var links: [Key: SecureConnection] = [:]
    private let queue: DispatchQueue

    init(queue: DispatchQueue) { self.queue = queue }

    var count: Int { links.count }

    /// Starts `link`. On `.ready` the link no longer reports to anyone: the owner sets
    /// `onEvent` before returning.
    func start(_ link: SecureConnection, as key: Key, timeout: TimeInterval? = nil,
               ended: @escaping (SecureConnection, End) -> Void) {
        let deadline = timeout.map { DispatchTime.now() + $0 }
        links[key] = link
        link.onEvent = { [weak self, weak link] event in
            guard let self, let link, self.links[key] === link else { return }
            let end: End
            switch event {
            case .ready:
                // Ready may be delivered before a timer that is already due.
                // Do not hand the app a socket after this slot's deadline.
                if let deadline, DispatchTime.now() >= deadline {
                    self.links[key] = nil
                    link.cancel()
                    ended(link, .failed(.timedOut, nil))
                    return
                }
                end = .ready
            case .pathRejected(let observed): end = .failed(PeerCandidateFailure(rejectedPath: observed), observed)
            case .closed(let error): end = .failed(PeerCandidateFailure(closedWith: error), nil)
            case .data: return // Not possible before the link is ready.
            }
            self.links[key] = nil
            if case .ready = end { link.onEvent = nil }
            ended(link, end)
        }
        link.start()
        guard let deadline else { return }
        queue.asyncAfter(deadline: deadline) { [weak self, weak link] in
            guard let self, let link, self.links[key] === link else { return }
            self.links[key] = nil
            link.cancel()
            ended(link, .failed(.timedOut, nil))
        }
    }

    /// Cancels the attempt held under `key` without a report.
    func cancel(_ key: Key) { links.removeValue(forKey: key)?.cancel() }

    func cancelAll() {
        let all = links.values
        links = [:]
        all.forEach { $0.cancel() }
    }
}

/// The listeners' shared rule (W1.2, S1.4): up to `maximumPending` incoming connections
/// run the bound handshake at once, each for at most `timeout`. The first that becomes
/// ready is handed over through `onBound`, every other attempt is cancelled and new
/// connections are refused until `acceptNext` or `stop`. More connections than
/// `maximumPending` are refused while full. The base of `PeerWiFiListener` and `USBDataListener`.
public class HandshakeListener {
    /// The bound link, ready for records. The listener no longer reports its events: set
    /// `onEvent` before returning.
    public var onBound: ((SecureConnection) -> Void)?
    /// One incoming connection ended without binding, for traces. No endpoint details.
    public var onAttemptFailed: ((PeerCandidateFailure, ObservedPath?) -> Void)?
    /// The listener itself failed (for example, it could not be created or advertised).
    public var onFailure: ((Error) -> Void)?

    let queue: DispatchQueue
    private(set) var generation = 0
    private let maximumPending: Int
    private let timeout: TimeInterval
    private let readyTimeout: TimeInterval?
    private let pending: PendingLinks<ObjectIdentifier>
    private var listener: NWListener?
    private var makeSession: (() throws -> SecureStreamSession)?
    private var bound = false

    init(queue: DispatchQueue, maximumPending: Int, timeout: TimeInterval, readyTimeout: TimeInterval?) {
        self.queue = queue
        self.maximumPending = maximumPending
        self.timeout = timeout
        self.readyTimeout = readyTimeout
        pending = PendingLinks(queue: queue)
    }

    /// Stops any earlier run and returns the new run's generation, for `run`.
    func begin(makeSession: @escaping () throws -> SecureStreamSession) -> Int {
        stop()
        self.makeSession = makeSession
        return generation
    }

    /// Starts `listener` for the run `begin` returned.
    func run(_ listener: NWListener, generation current: Int) {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.generation == current else { return connection.cancel() }
            self.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current, case .failed(let error) = state else { return }
            self.onFailure?(error)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        generation &+= 1
        listener?.cancel()
        listener = nil
        pending.cancelAll()
        makeSession = nil
        bound = false
    }

    func acceptNext() {
        guard listener != nil, makeSession != nil else { return }
        bound = false
    }

    private func accept(_ connection: NWConnection) {
        guard !bound, pending.count < maximumPending, let makeSession,
              let session = try? makeSession() else {
            connection.cancel()
            onAttemptFailed?(.connectionFailed, nil)
            return
        }
        let link = SecureConnection(connection: connection, session: session, queue: queue, readyTimeout: readyTimeout)
        pending.start(link, as: ObjectIdentifier(link), timeout: timeout) { [weak self] link, end in
            guard let self else { return }
            switch end {
            case .ready:
                self.bound = true
                self.pending.cancelAll()
                self.onBound?(link)
            case .failed(let failure, let observed):
                self.onAttemptFailed?(failure, observed)
            }
        }
    }
}

/// iPhone side of an explicitly selected USB link: a loopback listener that usbmuxd
/// forwards the Mac's connection to. Started only while the gateway has USB armed.
///
/// Since S1.4 it follows the same rule as `PeerWiFiListener` (`HandshakeListener`): up
/// to `maximumPending` loopback connections run the bound handshake at once, each for at
/// most `handshakeTimeout`; the first whose key confirmation opens is handed over through
/// `onBound`, every other attempt is cancelled and new connections are refused until
/// `stop`. Another iPhone app that connects first, or a replayed handshake message 1,
/// costs one pending slot for a few seconds instead of holding the gateway's USB link.
/// More connections than `maximumPending` are refused while full.
public final class USBDataListener: HandshakeListener {
    public static let defaultPort: UInt16 = 7893
    public static let maximumPending = 4
    /// Loopback connects at once and the Mac writes message 1 straight away, so a
    /// genuine handshake and confirmation take well under a second.
    public static let handshakeTimeout: TimeInterval = 5

    public init(queue: DispatchQueue) {
        super.init(queue: queue, maximumPending: USBDataListener.maximumPending,
                   timeout: USBDataListener.handshakeTimeout, readyTimeout: USBDataListener.handshakeTimeout)
    }

    /// Holds pending handshakes and binds the first that confirms.
    /// - Parameter makeSession: a fresh responder session (armed for `.usb`) per connection.
    public func start(port: UInt16 = USBDataListener.defaultPort,
                      makeSession: @escaping () throws -> SecureStreamSession) throws {
        let current = begin(makeSession: makeSession)
        let parameters = tcpParameters()
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        try run(NWListener(using: parameters, on: nwPort), generation: current)
    }
}

/// Mac side: advertises a listener for one data-link session and binds the first
/// connection that completes the handshake (`HandshakeListener`). The Mac is the
/// initiator, so it is ready once message 2 verifies (a recorded message 2 cannot be
/// replayed: it depends on this connection's fresh ephemeral key), and its key
/// confirmation is already written when `onBound` runs. Up to `maximumPending`
/// handshakes run at once, each for at most `handshakeTimeout`, so a stranger who
/// connects and stalls holds a slot for seconds, not for the session; more connections
/// than that are refused while full. Once one binds, every other attempt is cancelled
/// and new connections are refused until `acceptNext` or `stop`. The Mac sends
/// message 1 only after the path check accepts the connection.
public final class PeerWiFiListener: HandshakeListener {
    public static let maximumPending = 4
    public static let handshakeTimeout: TimeInterval = 6

    public init(queue: DispatchQueue) {
        super.init(queue: queue, maximumPending: PeerWiFiListener.maximumPending,
                   timeout: PeerWiFiListener.handshakeTimeout, readyTimeout: SecureConnection.defaultReadyTimeout)
    }

    /// Publishes `_topspot._tcp` with a session-specific instance name and TXT tag, on
    /// peer-to-peer interfaces only where the system honours the prohibitions. Listener
    /// errors arrive through `onFailure`.
    /// - Parameter makeSession: a fresh initiator session for each incoming connection.
    public func start(sessionHash: Data, makeSession: @escaping () throws -> SecureStreamSession) throws {
        let current = begin(makeSession: makeSession)
        let tag = PeerDiscoveryTag.tag(sessionHash: sessionHash)
        NonPeerInterfaces.read(queue: queue) { [weak self] excluded in
            guard let self, self.generation == current else { return }
            do {
                let listener = try NWListener(using: TopspotBonjour.parameters(prohibiting: excluded))
                listener.service = NWListener.Service(name: "ts-" + tag, type: TopspotBonjour.serviceType,
                                                      txtRecord: NWTXTRecord([TopspotBonjour.tagKey: tag]))
                self.run(listener, generation: current)
            } catch {
                self.onFailure?(error)
            }
        }
    }

    /// W2.3 listener recreation (docs/RECOVERY.md edit 4): accept the next handshake on the
    /// running listener, keeping its advertisement and session. Does nothing on a stopped
    /// listener.
    ///
    /// After a link binds, the listener refuses new connections; this lets it take one more,
    /// under the same rules as the first: the same Bonjour instance name and session tag, the
    /// same `makeSession` (so every new link runs its own session-bound handshake with key
    /// confirmation), at most `maximumPending` handshakes at once, each for at most
    /// `handshakeTimeout`, and the first that completes is handed over through `onBound`.
    /// A link already handed over is not touched: its owner closes it. The caller decides when
    /// reuse is allowed (`RecoverySettings.peerWiFiListenerOnOpen`); a listener started for
    /// another control session must be stopped and started again, never reused.
    ///
    /// The advertisement stays up while a link is bound so that this reuse needs no new
    /// Bonjour registration; connections that arrive meanwhile are refused at once.
    ///
    /// Status: not yet compiled.
    public override func acceptNext() { super.acceptNext() }
}

/// iPhone side: finds the Mac's listener for this session and binds a link to it.
/// "Binds" means the link's session is ready: the Mac's key confirmation opened as the
/// first record (S1.4). A host that answers with a replayed message 1 gets message 2 but
/// cannot confirm, so its attempt fails or times out like any other bad candidate.
///
/// Keeps browsing while it dials, and tries every advertised endpoint carrying the
/// session's tag in the order `PeerCandidates` gives, until one completes the bound
/// handshake, the attempts run out or the deadline passes. A copied advertisement
/// therefore costs one failed attempt instead of blocking peer Wi-Fi. A target seen on
/// a peer interface is dialed pinned to that interface; targets on any other interface
/// are never dialed. Browsing stops once a link is bound, the search ends or no further
/// dial is possible (every attempt used).
public final class PeerWiFiDialer {
    /// The bound link, ready for records. The dialer has stopped and no longer reports
    /// its events: set `onEvent` before returning.
    public var onBound: ((SecureConnection) -> Void)?
    /// One attempt ended without binding, for traces. No endpoint details.
    public var onAttemptFailed: ((PeerCandidateFailure, ObservedPath?) -> Void)?
    /// No candidate bound within the limits. The dialer has stopped; report the data
    /// link as failed.
    public var onExhausted: ((PeerCandidateExhaustion) -> Void)?
    public var onDial: ((_ direct: Bool) -> Void)?
    private var directTarget: Target?

    private struct Target: Hashable {
        let endpoint: NWEndpoint
        let interfaceName: String?
    }

    private let queue: DispatchQueue
    private let clock: () -> TimeInterval
    private var browser: NWBrowser?
    private var candidates: PeerCandidates<Target>?
    private var makeSession: (() throws -> SecureStreamSession)?
    private var interfaces: [String: NWInterface] = [:]
    private var prohibited: [NWInterface] = []
    private let pending: PendingLinks<Target>
    private var wakeup: (until: TimeInterval, work: DispatchWorkItem)?
    private var generation = 0

    public init(queue: DispatchQueue, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.queue = queue
        self.clock = clock
        pending = PendingLinks(queue: queue)
    }

    /// - Parameter makeSession: a fresh responder session for each attempt.
    public func start(sessionHash: Data, configuration: PeerCandidateConfiguration = PeerCandidateConfiguration(),
                      makeSession: @escaping () throws -> SecureStreamSession) {
        stop()
        let current = generation
        let wanted = PeerDiscoveryTag.tag(sessionHash: sessionHash)
        candidates = PeerCandidates(configuration: configuration, startedAt: clock())
        self.makeSession = makeSession
        NonPeerInterfaces.read(queue: queue) { [weak self] excluded in
            guard let self, self.generation == current else { return }
            self.prohibited = excluded
            self.browse(tag: wanted, generation: current)
            // If browsing has produced no eligible dial, resolve the known instance
            // directly. Use the same attempt budget, path checks and authentication.
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.generation == current, self.browser != nil,
                      self.candidates?.attemptsMade == 0 else { return }
                let endpoint = NWEndpoint.service(name: "ts-" + wanted, type: TopspotBonjour.serviceType,
                                                  domain: "local.", interface: nil)
                self.directTarget = Target(endpoint: endpoint, interfaceName: nil)
                self.resultsChanged([], tag: wanted)
            }
        }
        evaluate()
    }

    public func stop() {
        generation &+= 1
        wakeup?.work.cancel()
        wakeup = nil
        stopBrowsing()
        pending.cancelAll()
        candidates = nil
        directTarget = nil
        makeSession = nil
        interfaces = [:]
        prohibited = []
    }

    private func browse(tag wanted: String, generation current: Int) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: TopspotBonjour.serviceType, domain: nil),
                                using: TopspotBonjour.parameters(prohibiting: prohibited))
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.generation == current, self.browser === browser else { return }
            self.resultsChanged(results, tag: wanted)
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.generation == current, self.browser === browser,
                  case .failed = state else { return }
            self.candidates?.discoveryFailed()
            self.stopBrowsing()
            self.evaluate()
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    private func detachBrowser() -> NWBrowser? {
        let retired = browser
        browser = nil
        retired?.browseResultsChangedHandler = nil
        retired?.stateUpdateHandler = nil
        return retired
    }

    private func stopBrowsing() {
        detachBrowser()?.cancel()
    }

    private func resultsChanged(_ results: Set<NWBrowser.Result>, tag wanted: String) {
        var advertisements: [PeerAdvertisement<Target>] = []
        for result in results {
            guard case .bonjour(let txt) = result.metadata, txt[TopspotBonjour.tagKey] == wanted else { continue }
            for interface in result.interfaces { interfaces[interface.name] = interface }
            // One target per interface the result was seen on; a result with none is one unscoped target.
            let names: [String?] = result.interfaces.isEmpty ? [nil] : result.interfaces.map { Optional($0.name) }
            advertisements += names.map { PeerAdvertisement(id: Target(endpoint: result.endpoint, interfaceName: $0), interfaceName: $0) }
        }
        if let directTarget, !advertisements.contains(where: { $0.id == directTarget }) {
            advertisements.append(PeerAdvertisement(id: directTarget, interfaceName: nil))
        }
        candidates?.update(advertisements, now: clock())
        evaluate()
    }

    private func evaluate() {
        while let decision = candidates?.next(now: clock()) {
            switch decision {
            case .dial(let target):
                dial(target)
            case .abandon(let target):
                pending.cancel(target)
                onAttemptFailed?(.timedOut, nil)
            case .wait(let until):
                // Power: with every attempt used, no advertisement can be dialed any more.
                if let candidates, candidates.attemptsMade >= candidates.configuration.maximumAttempts { stopBrowsing() }
                schedule(at: until)
                return
            case .exhausted(let reason):
                return exhaust(reason)
            case .bound:
                return
            }
        }
    }

    private func dial(_ target: Target) {
        guard let makeSession, let session = try? makeSession() else {
            // A local fault: no attempt can bind, so end the search now.
            return exhaust(.attempts)
        }
        let pinned = target.interfaceName.flatMap { interfaces[$0] }
        onDial?(target == directTarget)
        let connection = NWConnection(to: target.endpoint,
                                      using: TopspotBonjour.parameters(prohibiting: prohibited, requiring: pinned))
        let link = SecureConnection(connection: connection, session: session, queue: queue)
        // Timeouts come from `PeerCandidates` (`.abandon`), not from `PendingLinks`.
        pending.start(link, as: target) { [weak self] link, end in
            guard let self else { return }
            switch end {
            case .ready:
                // The queue may deliver ready before an already-due timer. PendingLinks
                // released this socket on ready, so close it explicitly if time ran out.
                guard self.candidates?.succeeded(target, now: self.clock()) == true else {
                    link.cancel()
                    return self.evaluate()
                }
                // `stop()` cancels every other attempt and wakeup before the hand-over;
                // only an accepted link keeps the detached browser alive until it finishes.
                guard let report = self.onBound else {
                    self.stop()
                    link.cancel()
                    return
                }
                if let retainedBrowser = self.detachBrowser() { link.holdDiscovery(retainedBrowser) }
                self.stop()
                report(link)
            case .failed(let failure, let observed):
                self.candidates?.failed(target, failure, now: self.clock())
                self.onAttemptFailed?(failure, observed)
                self.evaluate()
            }
        }
    }

    private func exhaust(_ reason: PeerCandidateExhaustion) {
        let report = onExhausted
        stop()
        report?(reason)
    }

    private func schedule(at time: TimeInterval) {
        // Bonjour can deliver many equivalent snapshots before any timeout or retry.
        // Keep the queued wake if its absolute deadline hasn't moved.
        guard wakeup?.until != time else { return }
        wakeup?.work.cancel()
        let current = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == current, self.wakeup?.until == time else { return }
            self.wakeup = nil
            self.evaluate()
        }
        wakeup = (time, item)
        queue.asyncAfter(deadline: .now() + max(0, time - clock()), execute: item)
    }
}
#endif
