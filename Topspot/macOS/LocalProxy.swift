import Foundation
import Network
import PassthroughCore

/// The Mac's loopback entry point: applications speak SOCKS5 to 127.0.0.1, and each
/// connection is carried as one mux stream to the iPhone's SOCKS5 server, which opens
/// the real socket over cellular. Mirrors the inherited `LocalForwarder`, but over a
/// Topspot mux instead of a `PhoneDevice`. Never listens beyond loopback.
///
/// Traffic is counted where `Splice` reads it: uplink bytes when they are taken from an
/// application's socket (bytes offered, before the mux or the link has carried them),
/// downlink bytes when they arrive from the mux for an application. The counters are
/// cumulative for the proxy's lifetime, never reset by `stop()`, and safe to read from any
/// queue; `DemandMeter` turns them into rates.
///
/// Status: not yet compiled on an Apple SDK.
final class LocalProxy {
    static let defaultPort: UInt16 = 17890
    static let gatewaySOCKSPort: UInt16 = 7890

    /// A consistent snapshot of the proxy's traffic.
    struct Counters: Equatable {
        /// Bytes accepted from applications for sending.
        var bytesUp: UInt64 = 0
        /// Bytes delivered to applications from the mux.
        var bytesDown: UInt64 = 0
        /// Application connections currently spliced to mux streams.
        var openConnections = 0
        /// Application connections accepted since launch.
        var acceptedConnections: UInt64 = 0
    }

    let port: UInt16
    private let countersLock = NSLock()
    private var current = Counters()
    private var listener: NWListener?
    private var splices: [ObjectIdentifier: Splice] = [:]
    private let queue = DispatchQueue(label: "topspot.proxy")
    private let muxLock = NSLock()
    private var currentMux: Mux?
    /// Set on the main queue when a data link is attached or retired, read on the proxy
    /// queue for each new connection, so the reference is lock-protected.
    var mux: Mux? {
        get { muxLock.lock(); defer { muxLock.unlock() }; return currentMux }
        set { muxLock.lock(); currentMux = newValue; muxLock.unlock() }
    }

    init(port: UInt16 = LocalProxy.defaultPort) { self.port = port }

    /// Read from the main queue by the demand sampler; written on the proxy queue.
    var counters: Counters {
        countersLock.lock()
        defer { countersLock.unlock() }
        return current
    }

    var bytesUp: UInt64 { counters.bytesUp }
    var bytesDown: UInt64 { counters.bytesDown }

    private func updateCounters(_ change: (inout Counters) -> Void) {
        countersLock.lock()
        change(&current)
        countersLock.unlock()
    }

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
            updateCounters { $0.openConnections = 0 }
        }
    }

    private func accept(_ connection: NWConnection) {
        // No mux means no authenticated data link: refuse rather than queue.
        guard let mux, !mux.isClosed else { connection.cancel(); return }
        let client = ConnectionStream(connection, queue: queue)
        let remote = mux.open(port: Self.gatewaySOCKSPort)
        var key: ObjectIdentifier?
        let splice = Splice(client, remote, queue: queue, onBytes: { [weak self] up, count in
            let bytes = UInt64(max(0, count))
            self?.updateCounters { if up { $0.bytesUp &+= bytes } else { $0.bytesDown &+= bytes } }
        }, onClose: { [weak self] in
            guard let self, let key, self.splices.removeValue(forKey: key) != nil else { return }
            self.updateCounters { $0.openConnections -= 1 }
        })
        key = ObjectIdentifier(splice)
        splices[key!] = splice
        updateCounters {
            $0.openConnections += 1
            $0.acceptedConnections &+= 1
        }
        splice.start()
    }
}
