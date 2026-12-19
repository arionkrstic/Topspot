#if canImport(Network)
import Foundation
import Network
import TopspotCore
import TopspotSecurity

/// Peer-to-peer Wi-Fi data links on Network.framework. The Mac listens and the iPhone
/// dials, as in the inherited `WirelessListener`/`WirelessDialer`. Both ends opt in to
/// peer-to-peer interfaces, then check the path actually used with `PathClassifier`
/// and refuse anything that is not a peer link (shared Wi-Fi, Personal Hotspot). Every
/// byte after the bound handshake is sealed by `SecureStreamSession`.
///
/// Status: written against the public Network API; not yet compiled on an Apple SDK.
public enum TopspotBonjour {
    public static let serviceType = "_topspot._tcp"
    public static let tagKey = "t"

    public static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        // Data never rides the cellular interface on the link itself.
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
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

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let path = connection.currentPath
            let names = path?.availableInterfaces.map(\.name) ?? []
            let addresses = [path?.localEndpoint, path?.remoteEndpoint].compactMap(Self.ipv4)
            let observed = PathClassifier.classify(interfaceNames: names, addresses: addresses)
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

/// Mac side: advertises a listener for one control session.
public final class PeerWiFiListener {
    public var onConnection: ((NWConnection) -> Void)?
    public var onFailure: ((Error) -> Void)?
    private var listener: NWListener?
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    /// Publishes `_topspot._tcp` with a random instance name and the session's tag.
    public func start(sessionHash: Data) throws {
        stop()
        let listener = try NWListener(using: TopspotBonjour.parameters())
        let txt = NWTXTRecord([TopspotBonjour.tagKey: PeerDiscoveryTag.tag(sessionHash: sessionHash)])
        listener.service = NWListener.Service(name: UUID().uuidString, type: TopspotBonjour.serviceType, txtRecord: txt)
        listener.newConnectionHandler = { [weak self] connection in self?.onConnection?(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onFailure?(error) }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// iPhone side: finds the Mac's listener for this session and dials it.
public final class PeerWiFiDialer {
    public var onEndpoint: ((NWEndpoint) -> Void)?
    private var browser: NWBrowser?
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public func start(sessionHash: Data) {
        stop()
        let wanted = PeerDiscoveryTag.tag(sessionHash: sessionHash)
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: TopspotBonjour.serviceType, domain: nil),
                                using: TopspotBonjour.parameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                guard case .bonjour(let txt) = result.metadata, txt[TopspotBonjour.tagKey] == wanted else { continue }
                self?.onEndpoint?(result.endpoint)
                return
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func connection(to endpoint: NWEndpoint) -> NWConnection {
        NWConnection(to: endpoint, using: TopspotBonjour.parameters())
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}
#endif
