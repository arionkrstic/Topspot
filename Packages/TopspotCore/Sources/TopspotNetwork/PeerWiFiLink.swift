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
/// `SecureStreamSession`. What each setting does and what stays a runtime check is in
/// docs/LINKS.md.
///
/// Status: written against the public Network API (iOS 17, macOS 14); not yet compiled
/// on an Apple SDK.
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
    /// A link that closed before binding: a cryptographic failure means the peer is not
    /// the paired device for this session and transport; a network error or a plain
    /// close may be the real peer refusing while busy.
    init(closedWith error: Error?) {
        if let error, !(error is NWError) {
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
public final class SecureConnection {
    public let connection: NWConnection
    public var onEvent: ((PeerWiFiLinkEvent) -> Void)?
    private var session: SecureStreamSession
    private let queue: DispatchQueue
    private var announcedReady = false
    private let expected: TransportKind

    public init(connection: NWConnection, session: SecureStreamSession, queue: DispatchQueue) {
        self.connection = connection
        self.session = session
        self.queue = queue
        expected = session.transport
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.start(queue: queue)
    }

    /// For a connection that is already open and has no meaningful path to classify,
    /// such as the Mac's usbmuxd socket (`USBMux.connect`). Authentication still comes
    /// from the bound handshake.
    public func adoptOpenConnection() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error): self?.close(error)
            case .cancelled: self?.onEvent?(.closed(nil)); self?.onEvent = nil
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
        connection.cancel()
        onEvent?(.closed(error))
        onEvent = nil
    }

    /// Ends the connection without reporting an event: for an attempt the caller gave up.
    public func cancel() {
        onEvent = nil
        connection.cancel()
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
            flush()
            receive()
        case .failed(let error):
            close(error)
        case .cancelled:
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
                    let records = try self.session.receive(data)
                    self.flush()
                    if self.session.isEstablished, !self.announcedReady {
                        self.announcedReady = true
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
public final class USBDataListener {
    public static let defaultPort: UInt16 = 7893
    public var onConnection: ((NWConnection) -> Void)?
    private var listener: NWListener?
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public func start(port: UInt16 = USBDataListener.defaultPort) throws {
        stop()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in self?.onConnection?(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// Mac side: advertises a listener for one data-link session and binds the first
/// connection that completes the handshake. Up to `maximumPending` handshakes run at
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
            break // Not possible before the handshake completes.
        }
    }
}

/// iPhone side: finds the Mac's listener for this session and binds a link to it.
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
            break // Not possible before the handshake completes.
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
