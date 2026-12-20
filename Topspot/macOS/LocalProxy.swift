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

    /// Opt-in, in-memory test observer. No destination, payload, wall clock or
    /// session identifier. Never forwarded to the ordinary app log or export.
    struct Phase: Sendable {
        enum Stage: String, Sendable {
            case accepted, noMux, retired, unavailable, limited, streamAllocated
            case firstClientBytesRead, methodBytesRead, registrationExpired, idleExpired, expired, closed
        }
        let stage: Stage
        let admission: UInt64
        let generation: UInt64
        let elapsedNanos: UInt64
        /// Only provided on allocation, for same-mux/controlled-fixture matching.
        let stream: UInt32?
    }
    private let observe: (@Sendable (Phase) -> Void)?
    private var nextAdmission: UInt64 = 0
    private let countersLock = NSLock()
    private var current = Counters()
    let endpoint: LoopbackProxyListener
    private var splices: [UInt64: Splice] = [:]
    /// Registration is local work. A browser may then wait before sending any
    /// bytes. Once it starts, give the gateway its own method-reply budget.
    /// An established stream has no local handshake timer.
    private struct Greeting {
        enum Wait { case registration, firstByte, method }
        let timer: DispatchSourceTimer
        var due: DispatchTime
        var wait: Wait = .registration
        var sawClientBytes = false
        var replyBytes = 0
        mutating func arm(_ phase: Wait, after interval: DispatchTimeInterval) {
            wait = phase
            due = .now() + interval
            timer.schedule(deadline: due)
        }
    }
    private var greetings: [UInt64: Greeting] = [:]
    private let greetingTimeout: DispatchTimeInterval
    private let maximumPendingGreetings: Int
    private let registrationTimeout: DispatchTimeInterval
    private let firstByteTimeout: DispatchTimeInterval
    private let queue = DispatchQueue(label: "topspot.proxy")
    private let muxLock = NSLock()
    private var currentMux: Mux?
    private var generation: UInt64 = 0
    /// Set on the main queue when a data link is attached or retired, read on the proxy
    /// queue for each new connection, so the reference is lock-protected.
    var mux: Mux? {
        get { muxLock.withLock { currentMux } }
        set { muxLock.withLock {
            if currentMux !== newValue { generation &+= 1 }
            currentMux = newValue
        } }
    }

    init(port: UInt16 = LocalProxy.defaultPort, greetingTimeout: DispatchTimeInterval = .seconds(8),
         maximumPendingGreetings: Int = 128, registrationTimeout: DispatchTimeInterval = .seconds(2),
         firstByteTimeout: DispatchTimeInterval = .seconds(8), observe: (@Sendable (Phase) -> Void)? = nil) {
        precondition(maximumPendingGreetings > 0)
        self.maximumPendingGreetings = maximumPendingGreetings
        self.registrationTimeout = registrationTimeout
        self.firstByteTimeout = firstByteTimeout
        self.observe = observe
        self.greetingTimeout = greetingTimeout
        endpoint = LoopbackProxyListener(port: port)
        endpoint.onConnection = { [weak self] connection in
            guard let self else { return connection.cancel() }
            let (acceptedMux, gen) = self.muxLock.withLock { (self.currentMux, self.generation) }
            self.queue.async { [weak self] in
                guard let self else { return connection.cancel() }
                self.nextAdmission &+= 1
                let admission = self.nextAdmission
                let mark = self.makeMark(admission: admission, generation: gen)
                mark?(.accepted, nil)
                guard let acceptedMux else { mark?(.noMux, nil); return connection.cancel() }
                guard self.muxLock.withLock({ self.generation == gen && self.currentMux === acceptedMux })
                else { mark?(.retired, nil); return connection.cancel() }
                guard !acceptedMux.isClosed, !acceptedMux.isSuspended
                else { mark?(.unavailable, nil); return connection.cancel() }
                self.accept(connection, over: acceptedMux, key: admission, mark: mark)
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

    private typealias Mark = @Sendable (Phase.Stage, UInt32?) -> Void
    private func makeMark(admission: UInt64, generation: UInt64) -> Mark? {
        guard let observe else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds
        return { stage, stream in
            observe(Phase(stage: stage, admission: admission, generation: generation,
                          elapsedNanos: DispatchTime.now().uptimeNanoseconds &- start, stream: stream))
        }
    }

    private func accept(_ connection: NWConnection, over mux: Mux, key: UInt64, mark: Mark?) {
        // Limit only clients which have not received the method selection. An
        // established (possibly idle) browser stream does not occupy this budget.
        guard greetings.count < maximumPendingGreetings else { mark?(.limited, nil); return connection.cancel() }
        let client = ConnectionStream(connection, queue: queue)
        let cutoff = DispatchTime.now() + registrationTimeout
        let remote = mux.open(port: MuxSession.socksPort, requireActiveTransport: true,
                              registrationDeadline: cutoff) { [weak self] stream in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, var g = self.greetings[key], g.wait == .registration else { return }
                mark?(.streamAllocated, stream)
                if g.sawClientBytes { g.arm(.method, after: self.greetingTimeout) }
                else { g.arm(.firstByte, after: self.firstByteTimeout) }
                self.greetings[key] = g
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let splice = Splice(client, remote, queue: queue, onBytes: { [weak self] up, count in
            guard let self else { return }
            if up, var g = self.greetings[key], !g.sawClientBytes {
                g.sawClientBytes = true
                mark?(.firstClientBytesRead, nil)
                if g.wait == .firstByte { g.arm(.method, after: self.greetingTimeout) }
                self.greetings[key] = g
            }
            let bytes = UInt64(max(0, count))
            self.updateCounters { if up { $0.bytesUp &+= bytes } else { $0.bytesDown &+= bytes } }
            // Count actual downstream bytes. A locally generated reply would
            // disguise a dead mux. A single method byte is not a full reply.
            if !up, var greeting = self.greetings[key] {
                greeting.replyBytes += count
                if greeting.replyBytes >= 2 {
                    self.endGreeting(key)
                    // Read by the Mac from the mux, not yet acknowledged by the application.
                    mark?(.methodBytesRead, nil)
                }
                else { self.greetings[key] = greeting }
            }
        }, onClose: { [weak self] in
            mark?(.closed, nil)
            guard let self, self.splices.removeValue(forKey: key) != nil else { return }
            self.endGreeting(key)
            self.updateCounters { $0.openConnections -= 1 }
        })
        splices[key] = splice
        greetings[key] = Greeting(timer: timer, due: cutoff)
        timer.setEventHandler { [weak self, weak splice] in
            guard let self, let splice, self.splices[key] === splice,
                  let greeting = self.greetings[key], DispatchTime.now() >= greeting.due else { return }
            self.endGreeting(key)
            switch greeting.wait {
            case .registration: mark?(.registrationExpired, nil)
            case .firstByte: mark?(.idleExpired, nil)
            case .method: mark?(.expired, nil)
            }
            splice.close()
        }
        timer.schedule(deadline: cutoff)
        timer.resume()
        updateCounters { $0.openConnections += 1 }
        splice.start()
    }

    private func endGreeting(_ key: UInt64) {
        greetings.removeValue(forKey: key)?.timer.cancel()
    }
}
