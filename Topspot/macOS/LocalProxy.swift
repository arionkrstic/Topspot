import Foundation
import Network
import PassthroughCore

/// The Mac's loopback entry point: applications speak SOCKS5 to 127.0.0.1, and each
/// connection is carried as one mux stream to the iPhone's SOCKS5 server, which opens
/// the real socket over cellular. Mirrors the inherited `LocalForwarder`, but over a
/// Topspot mux instead of a `PhoneDevice`. Never listens beyond loopback.
///
/// Status: not yet compiled on an Apple SDK.
final class LocalProxy {
    static let defaultPort: UInt16 = 17890
    static let gatewaySOCKSPort: UInt16 = 7890

    let port: UInt16
    private(set) var bytesUp: Int = 0
    private(set) var bytesDown: Int = 0
    private var listener: NWListener?
    private var splices: [ObjectIdentifier: Splice] = [:]
    private let queue = DispatchQueue(label: "topspot.proxy")
    var mux: Mux?

    init(port: UInt16 = LocalProxy.defaultPort) { self.port = port }

    func start() throws {
        guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [self] in
            splices.values.forEach { $0.close() }
            splices.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        // No mux means no authenticated data link: refuse rather than queue.
        guard let mux, !mux.isClosed else { connection.cancel(); return }
        let client = ConnectionStream(connection, queue: queue)
        let remote = mux.open(port: Self.gatewaySOCKSPort)
        var key: ObjectIdentifier?
        let splice = Splice(client, remote, queue: queue, onBytes: { [weak self] up, count in
            if up { self?.bytesUp += count } else { self?.bytesDown += count }
        }, onClose: { [weak self] in
            if let key { self?.splices[key] = nil }
        })
        key = ObjectIdentifier(splice)
        splices[key!] = splice
        splice.start()
    }
}
