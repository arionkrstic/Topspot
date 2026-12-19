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
/// on an Apple SDK. The S1.4 changes (ready deadline, USB pending handshakes) are not
/// yet compiled either.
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
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = prohibitedInterfaceTypes
        // The Mac marks a network it reaches through Personal Hotspot as expensive.
        parameters.prohibitExpensivePaths = true
        if !interfaces.isEmpty { parameters.prohibitedInterfaces = interfaces }
        if let interface { parameters.requiredInterface = interface }
        return parameters
    }
}

/// Reads, once, the interfaces present now that must never carry the peer link, by name
/// through `PathClassifier.excludedFromPeerLink`. An interface that appears later (a VPN
/// connecting) is not in the list; `.other` and the path check cover it.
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
    private let expected: TransportKind
    private let readyTimeout: TimeInterval?
    private let clock: () -> TimeInterval
    private var deadlineTimer: DispatchWorkItem?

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
    public var isReady: Bool { session.isEstablished }

    /// T1.4: the path class the path check accepted, nil before `.ready` (and always nil for
    /// `adoptOpenConnection()`, which has no path to classify). A class only, never an
    /// interface name or address, so it may go to the trace as `pathAccepted`.
    public private(set) var acceptedPath: ObservedPath?

    public func start() {
        armDeadline()
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.start(queue: queue)
    }

    /// For a connection that is already open and has no meaningful path to classify,
    /// such as the Mac's usbmuxd socket (`USBMux.connect`). Authentication still comes
    /// from the bound handshake.
    public func adoptOpenConnection() {
        armDeadline()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error): self?.close(error)
            case .cancelled: self?.disarmDeadline(); self?.onEvent?(.closed(nil)); self?.onEvent = nil
            default: break
            }
        }
        flush()
        receive()
    }

    public func send(_ bytes: Data) {
        do {
            try session.send(bytes)
            flush()
        } catch {
            close(error)
        }
    }

    public func close(_ error: Error? = nil) {
        disarmDeadline()
        connection.cancel()
        onEvent?(.closed(error))
        onEvent = nil
    }

    /// Ends the connection without reporting an event: for an attempt the caller gave up.
    public func cancel() {
        disarmDeadline()
        onEvent = nil
        connection.cancel()
    }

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
        guard !session.isEstablished, !session.hasFailed else { return }
        do {
            try session.enforceDeadline(now: clock())
        } catch {
            return close(error)
        }
        // The timer fired early by `clock`'s reckoning: wait out the rest.
        armDeadline()
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let path = connection.currentPath
            let names = path?.availableInterfaces.map(\.name) ?? []
            let endpoints = [path?.localEndpoint, path?.remoteEndpoint]
            let observed = PathClassifier.classify(interfaceNames: names, addresses: endpoints.compactMap(Self.ipv4),
                                                   scopedInterfaceNames: endpoints.compactMap(Self.scope))
            guard PathClassifier.accepts(observed, for: expected) else {
                onEvent?(.pathRejected(observed))
                close()
                return
            }
            acceptedPath = observed
            flush()
            receive()
        case .failed(let error):
            close(error)
        case .cancelled:
            disarmDeadline()
            onEvent?(.closed(nil))
            onEvent = nil
        default:
            break
        }
    }

    private func flush() {
        let bytes = session.takeOutput()
        guard !bytes.isEmpty else { return }
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            if let error { self?.close(error) }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    // Past the deadline, bytes that arrive before the timer runs still fail.
                    let records = try self.session.receive(data, now: self.clock())
                    // The initiator's key confirmation goes out here, before `.ready`.
                    self.flush()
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

/// iPhone side of an explicitly selected USB link: a loopback listener that usbmuxd
/// forwards the Mac's connection to. Started only while the gateway has USB armed.
///
/// With `start(port:makeSession:)` (S1.4) it mirrors `PeerWiFiListener`: up to
/// `maximumPending` loopback connections run the bound handshake at once, each for at most
/// `handshakeTimeout`; the first whose key confirmation opens is handed over through
/// `onBound`, every other attempt is cancelled and new connections are refused until
/// `stop`. Another iPhone app that connects first, or a replayed handshake message 1, now
/// costs one pending slot for a few seconds instead of holding the gateway's USB link.
/// More connections than `maximumPending` are refused while full.
///
/// `start(port:)` keeps the earlier behaviour for an app not yet moved over: every raw
/// connection goes to `onConnection`, and the app decides which to keep.
public final class USBDataListener {
    public static let defaultPort: UInt16 = 7893
    public static let maximumPending = 4
    /// Loopback connects at once and the Mac writes message 1 straight away, so a
    /// genuine handshake and confirmation take well under a second.
    public static let handshakeTimeout: TimeInterval = 5

    /// The bound link, ready for records (`start(port:makeSession:)` only). The listener
    /// no longer reports its events: set `onEvent` before returning.
    public var onBound: ((SecureConnection) -> Void)?
    /// One connection ended without binding, for traces. No endpoint details.
    public var onAttemptFailed: ((PeerCandidateFailure, ObservedPath?) -> Void)?
    /// The listener itself failed after it started.
    public var onFailure: ((Error) -> Void)?
    /// Every raw, unauthenticated connection (`start(port:)` only).
    public var onConnection: ((NWConnection) -> Void)?

    private var listener: NWListener?
    private var pending: [ObjectIdentifier: SecureConnection] = [:]
    private var makeSession: (() throws -> SecureStreamSession)?
    private var bound = false
    private var generation = 0
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    /// Earlier shape: hands every connection to `onConnection`.
    public func start(port: UInt16 = USBDataListener.defaultPort) throws {
        try listen(port: port, makeSession: nil)
    }

    /// Holds pending handshakes and binds the first that confirms.
    /// - Parameter makeSession: a fresh responder session (armed for `.usb`) per connection.
    public func start(port: UInt16 = USBDataListener.defaultPort,
                      makeSession: @escaping () throws -> SecureStreamSession) throws {
        try listen(port: port, makeSession: makeSession)
    }

    public func stop() {
        generation &+= 1
        listener?.cancel()
        listener = nil
        let attempts = Array(pending.values)
        pending = [:]
        for attempt in attempts { attempt.cancel() }
        makeSession = nil
        bound = false
    }

    private func listen(port: UInt16, makeSession: (() throws -> SecureStreamSession)?) throws {
        stop()
        let current = generation
        self.makeSession = makeSession
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let listener = try NWListener(using: parameters, on: nwPort)
        let authenticating = makeSession != nil
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.generation == current else {
                connection.cancel()
                return
            }
            if authenticating {
                self.accept(connection, generation: current)
            } else if let handler = self.onConnection {
                handler(connection)
            } else {
                connection.cancel()
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current, case .failed(let error) = state else { return }
            self.onFailure?(error)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection, generation current: Int) {
        guard !bound, pending.count < Self.maximumPending, let makeSession,
              let session = try? makeSession() else {
            connection.cancel()
            onAttemptFailed?(.connectionFailed, nil)
            return
        }
        let link = SecureConnection(connection: connection, session: session, queue: queue,
                                    readyTimeout: Self.handshakeTimeout)
        let key = ObjectIdentifier(link)
        pending[key] = link
        link.onEvent = { [weak self, weak link] event in
            guard let self, let link, self.generation == current, self.pending[key] === link else { return }
            self.attemptEvent(event, key: key, link: link)
        }
        link.start()
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self, weak link] in
            guard let self, let link, self.generation == current, self.pending[key] === link else { return }
            self.pending[key] = nil
            link.cancel()
            self.onAttemptFailed?(.timedOut, nil)
        }
    }

    private func attemptEvent(_ event: PeerWiFiLinkEvent, key: ObjectIdentifier, link: SecureConnection) {
        switch event {
        case .ready:
            pending[key] = nil
            bound = true
            let others = Array(pending.values)
            pending = [:]
            for other in others { other.cancel() }
            link.onEvent = nil
            onBound?(link)
        case .pathRejected(let observed):
            pending[key] = nil
            onAttemptFailed?(.wrongPath, observed)
        case .closed(let error):
            pending[key] = nil
            onAttemptFailed?(PeerCandidateFailure(closedWith: error), nil)
        case .data:
            break // Not possible before the link is ready.
        }
    }
}

/// Mac side: advertises a listener for one data-link session and binds the first
/// connection that completes the handshake. The Mac is the initiator, so it is ready once
/// message 2 verifies (a recorded message 2 cannot be replayed: it depends on this
/// connection's fresh ephemeral key), and its key confirmation is already written when
/// `onBound` runs. Up to `maximumPending` handshakes run at
/// once, each for at most `handshakeTimeout`, so a stranger who connects and stalls
/// holds a slot for seconds, not for the session; more connections than that are
/// refused while full. Once one binds, every other attempt is cancelled and new
/// connections are refused until `stop`. The Mac is the handshake initiator: it sends
/// message 1 only after the path check accepts the connection.
public final class PeerWiFiListener {
    /// The bound link, ready for records. The listener no longer reports its events:
    /// set `onEvent` before returning.
    public var onBound: ((SecureConnection) -> Void)?
    /// The listener itself failed (for example, it could not be created or advertised).
    public var onFailure: ((Error) -> Void)?
    /// One incoming connection ended without binding, for traces. No endpoint details.
    public var onAttemptFailed: ((PeerCandidateFailure, ObservedPath?) -> Void)?

    public static let maximumPending = 4
    public static let handshakeTimeout: TimeInterval = 6

    private var listener: NWListener?
    private var pending: [ObjectIdentifier: SecureConnection] = [:]
    private var makeSession: (() throws -> SecureStreamSession)?
    private var bound = false
    private var generation = 0
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    /// Publishes `_topspot._tcp` with a random instance name and the session's tag, on
    /// peer-to-peer interfaces only where the system honours the prohibitions. Listener
    /// errors arrive through `onFailure`.
    /// - Parameter makeSession: a fresh initiator session for each incoming connection.
    public func start(sessionHash: Data, makeSession: @escaping () throws -> SecureStreamSession) throws {
        stop()
        let current = generation
        self.makeSession = makeSession
        let tag = PeerDiscoveryTag.tag(sessionHash: sessionHash)
        NonPeerInterfaces.read(queue: queue) { [weak self] excluded in
            guard let self, self.generation == current else { return }
            do {
                try self.listen(tag: tag, prohibiting: excluded, generation: current)
            } catch {
                self.onFailure?(error)
            }
        }
    }

    public func stop() {
        generation &+= 1
        listener?.cancel()
        listener = nil
        let attempts = Array(pending.values)
        pending = [:]
        for attempt in attempts { attempt.cancel() }
        makeSession = nil
        bound = false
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
    /// Status: not yet compiled.
    public func acceptNext() {
        guard listener != nil, makeSession != nil else { return }
        bound = false
    }

    private func listen(tag: String, prohibiting excluded: [NWInterface], generation current: Int) throws {
        let listener = try NWListener(using: TopspotBonjour.parameters(prohibiting: excluded))
        let txt = NWTXTRecord([TopspotBonjour.tagKey: tag])
        listener.service = NWListener.Service(name: UUID().uuidString, type: TopspotBonjour.serviceType, txtRecord: txt)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.generation == current else {
                connection.cancel()
                return
            }
            self.accept(connection, generation: current)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current, case .failed(let error) = state else { return }
            self.onFailure?(error)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection, generation current: Int) {
        guard !bound, pending.count < Self.maximumPending, let makeSession,
              let session = try? makeSession() else {
            connection.cancel()
            onAttemptFailed?(.connectionFailed, nil)
            return
        }
        let link = SecureConnection(connection: connection, session: session, queue: queue)
        let key = ObjectIdentifier(link)
        pending[key] = link
        link.onEvent = { [weak self, weak link] event in
            guard let self, let link, self.generation == current, self.pending[key] === link else { return }
            self.attemptEvent(event, key: key, link: link)
        }
        link.start()
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self, weak link] in
            guard let self, let link, self.generation == current, self.pending[key] === link else { return }
            self.pending[key] = nil
            link.cancel()
            self.onAttemptFailed?(.timedOut, nil)
        }
    }

    private func attemptEvent(_ event: PeerWiFiLinkEvent, key: ObjectIdentifier, link: SecureConnection) {
        switch event {
        case .ready:
            pending[key] = nil
            bound = true
            let others = Array(pending.values)
            pending = [:]
            for other in others { other.cancel() }
            link.onEvent = nil
            onBound?(link)
        case .pathRejected(let observed):
            pending[key] = nil
            onAttemptFailed?(.wrongPath, observed)
        case .closed(let error):
            pending[key] = nil
            onAttemptFailed?(PeerCandidateFailure(closedWith: error), nil)
        case .data:
            break // Not possible before the link is ready.
        }
    }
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
/// are never dialed. Browsing stops once a link is bound or the search ends.
public final class PeerWiFiDialer {
    /// The bound link, ready for records. The dialer has stopped and no longer reports
    /// its events: set `onEvent` before returning.
    public var onBound: ((SecureConnection) -> Void)?
    /// One attempt ended without binding, for traces. No endpoint details.
    public var onAttemptFailed: ((PeerCandidateFailure, ObservedPath?) -> Void)?
    /// No candidate bound within the limits. The dialer has stopped; report the data
    /// link as failed.
    public var onExhausted: ((PeerCandidateExhaustion) -> Void)?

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
    private var pending: [Target: SecureConnection] = [:]
    private var wakeup: DispatchWorkItem?
    private var generation = 0

    public init(queue: DispatchQueue, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.queue = queue
        self.clock = clock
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
        }
        evaluate()
    }

    public func stop() {
        generation &+= 1
        wakeup?.cancel()
        wakeup = nil
        browser?.cancel()
        browser = nil
        let attempts = Array(pending.values)
        pending = [:]
        for attempt in attempts { attempt.cancel() }
        candidates = nil
        makeSession = nil
        interfaces = [:]
        prohibited = []
    }

    private func browse(tag wanted: String, generation current: Int) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: TopspotBonjour.serviceType, domain: nil),
                                using: TopspotBonjour.parameters(prohibiting: prohibited))
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.generation == current else { return }
            self.resultsChanged(results, tag: wanted)
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current, case .failed(_) = state else { return }
            // No new advertisements; attempts in flight continue and the deadline ends the search.
            self.browser?.cancel()
            self.browser = nil
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func resultsChanged(_ results: Set<NWBrowser.Result>, tag wanted: String) {
        var advertisements: [PeerAdvertisement<Target>] = []
        for result in results {
            guard case .bonjour(let txt) = result.metadata, txt[TopspotBonjour.tagKey] == wanted else { continue }
            if result.interfaces.isEmpty {
                advertisements.append(PeerAdvertisement(id: Target(endpoint: result.endpoint, interfaceName: nil), interfaceName: nil))
            }
            for interface in result.interfaces {
                interfaces[interface.name] = interface
                advertisements.append(PeerAdvertisement(id: Target(endpoint: result.endpoint, interfaceName: interface.name),
                                                        interfaceName: interface.name))
            }
        }
        candidates?.update(advertisements, now: clock())
        evaluate()
    }

    private func evaluate() {
        wakeup?.cancel()
        wakeup = nil
        while let decision = candidates?.next(now: clock()) {
            switch decision {
            case .dial(let target):
                dial(target)
            case .abandon(let target):
                pending.removeValue(forKey: target)?.cancel()
                onAttemptFailed?(.timedOut, nil)
            case .wait(let until):
                schedule(at: until)
                return
            case .exhausted(let reason):
                let report = onExhausted
                stop()
                report?(reason)
                return
            case .bound:
                return
            }
        }
    }

    private func dial(_ target: Target) {
        let current = generation
        guard let makeSession, let session = try? makeSession() else {
            // A local fault: no attempt can bind, so end the search now.
            let report = onExhausted
            stop()
            report?(.attempts)
            return
        }
        let pinned = target.interfaceName.flatMap { interfaces[$0] }
        let connection = NWConnection(to: target.endpoint,
                                      using: TopspotBonjour.parameters(prohibiting: prohibited, requiring: pinned))
        let link = SecureConnection(connection: connection, session: session, queue: queue)
        pending[target] = link
        link.onEvent = { [weak self, weak link] event in
            guard let self, let link, self.generation == current, self.pending[target] === link else { return }
            self.attemptEvent(event, target: target, link: link)
        }
        link.start()
    }

    private func attemptEvent(_ event: PeerWiFiLinkEvent, target: Target, link: SecureConnection) {
        switch event {
        case .ready:
            pending[target] = nil
            for other in candidates?.succeeded(target) ?? [] { pending.removeValue(forKey: other)?.cancel() }
            link.onEvent = nil
            let report = onBound
            stop()
            report?(link)
        case .pathRejected(let observed):
            pending[target] = nil
            candidates?.failed(target, .wrongPath, now: clock())
            onAttemptFailed?(.wrongPath, observed)
            evaluate()
        case .closed(let error):
            pending[target] = nil
            let failure = PeerCandidateFailure(closedWith: error)
            candidates?.failed(target, failure, now: clock())
            onAttemptFailed?(failure, nil)
            evaluate()
        case .data:
            break // Not possible before the link is ready.
        }
    }

    private func schedule(at time: TimeInterval) {
        let current = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == current else { return }
            self.evaluate()
        }
        wakeup = item
        queue.asyncAfter(deadline: .now() + max(0, time - clock()), execute: item)
    }
}
#endif
