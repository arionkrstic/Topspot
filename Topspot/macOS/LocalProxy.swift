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
/// The local listener alone is not evidence of a working SOCKS exchange.
final class LocalProxy {
    static let defaultPort: UInt16 = 17890

    /// A consistent snapshot of the proxy's traffic.
    struct Counters: Equatable {
        /// Bytes accepted from applications for sending.
        var bytesUp: UInt64 = 0
        /// Bytes delivered to applications from the mux.
        var bytesDown: UInt64 = 0
        /// Application connections currently spliced to mux streams.
        var openConnections = 0
    }

    private let countersLock = NSLock()
    private var current = Counters()
    let endpoint: LoopbackProxyListener
    private var splices: [ObjectIdentifier: Splice] = [:]
    /// Only the initial two-byte method reply has a local deadline. Established
    /// streams keep their normal idle and resumable-transfer behavior.
    private struct Greeting {
        let timer: DispatchSourceTimer
        var replyBytes = 0
    }
    private var greetings: [ObjectIdentifier: Greeting] = [:]
    private let greetingTimeout: DispatchTimeInterval
    private let queue = DispatchQueue(label: "topspot.proxy")
    private let muxLock = NSLock()
    private var currentMux: Mux?
    /// Set on the main queue when a data link is attached or retired, read on the proxy
    /// queue for each new connection, so the reference is lock-protected.
    var mux: Mux? {
        get { muxLock.withLock { currentMux } }
        set { muxLock.withLock { currentMux = newValue } }
    }

    init(port: UInt16 = LocalProxy.defaultPort, greetingTimeout: DispatchTimeInterval = .seconds(8)) {
        self.greetingTimeout = greetingTimeout
        endpoint = LoopbackProxyListener(port: port)
        endpoint.onConnection = { [weak self] connection in
            guard let self, let acceptedMux = self.mux else { return connection.cancel() }
            self.queue.async { [weak self] in
                guard let self, self.mux === acceptedMux,
                      !acceptedMux.isClosed, !acceptedMux.isSuspended else { return connection.cancel() }
                self.accept(connection, over: acceptedMux)
            }
        }
    }

    /// Read from the main queue by the demand sampler; written on the proxy queue.
    var counters: Counters { countersLock.withLock { current } }

    private func updateCounters(_ change: (inout Counters) -> Void) {
        countersLock.withLock { change(&current) }
    }

    func stop() {
        endpoint.stop()
        queue.async { [self] in
            greetings.values.forEach { $0.timer.cancel() }
            greetings.removeAll()
            splices.values.forEach { $0.close() }
            splices.removeAll()
            updateCounters { $0.openConnections = 0 }
        }
    }

    private func accept(_ connection: NWConnection, over mux: Mux) {
        // Limit only clients which have not received the method selection. An
        // established (possibly idle) browser stream does not occupy this budget.
        guard greetings.count < 128 else { return connection.cancel() }
        let key = ObjectIdentifier(connection)
        let client = ConnectionStream(connection, queue: queue)
        let remote = mux.open(port: MuxSession.socksPort)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let splice = Splice(client, remote, queue: queue, onBytes: { [weak self] up, count in
            guard let self else { return }
            let bytes = UInt64(max(0, count))
            self.updateCounters { if up { $0.bytesUp &+= bytes } else { $0.bytesDown &+= bytes } }
            // Count actual downstream bytes. A locally generated reply would
            // disguise a dead mux. A single method byte is not a full reply.
            if !up, var greeting = self.greetings[key] {
                greeting.replyBytes += count
                if greeting.replyBytes >= 2 { self.endGreeting(key) }
                else { self.greetings[key] = greeting }
            }
        }, onClose: { [weak self] in
            guard let self, self.splices.removeValue(forKey: key) != nil else { return }
            self.endGreeting(key)
            self.updateCounters { $0.openConnections -= 1 }
        })
        splices[key] = splice
        greetings[key] = Greeting(timer: timer)
        timer.setEventHandler { [weak self, weak splice] in
            guard let self, let splice, self.splices[key] === splice,
                  self.greetings[key] != nil else { return }
            self.endGreeting(key)
            splice.close()
        }
        timer.schedule(deadline: .now() + greetingTimeout)
        timer.resume()
        updateCounters { $0.openConnections += 1 }
        splice.start()
    }

    private func endGreeting(_ key: ObjectIdentifier) {
        greetings.removeValue(forKey: key)?.timer.cancel()
    }
}
