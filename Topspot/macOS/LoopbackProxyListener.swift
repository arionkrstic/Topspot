import Foundation
import Network

/// Owns only the app-facing IPv4 loopback socket. No peer discovery or Internet routing here.
final class LoopbackProxyListener {
    private let port: UInt16
    private var listener: NWListener?
    var onConnection: ((NWConnection) -> Void)?

    init(port: UInt16) { self.port = port }

    enum Availability: Equatable {
        case stopped, starting, ready, portInUse, unavailable

        var canRetry: Bool { self == .portInUse || self == .unavailable }
    }

    // All callbacks and public methods run on the main queue.
    private(set) var availability: Availability = .stopped {
        didSet { if availability != oldValue { onAvailability?(availability) } }
    }
    var onAvailability: ((Availability) -> Void)?

    func start(retrying: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard availability == .stopped || (retrying && availability.canRetry) else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            availability = .unavailable
            return
        }
        availability = .starting
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.acceptLocalOnly = true
        // The app-specific proxy port must not be shared with another listener.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        do {
            let source = try NWListener(using: parameters)
            listener = source
            source.stateUpdateHandler = { [weak self, weak source] state in
                guard let self, let source, self.listener === source else { return }
                switch state {
                case .ready:
                    self.availability = .ready
                case .waiting(let error), .failed(let error):
                    // A bind failure may arrive after start() returned. No timer or radio retry:
                    // only the user retries a failed local endpoint.
                    self.listener = nil
                    source.cancel()
                    self.availability = Self.failure(error)
                case .cancelled:
                    self.listener = nil
                    self.availability = .unavailable
                default:
                    break
                }
            }
            source.newConnectionHandler = { [weak self, weak source] connection in
                guard let self, let source, self.listener === source,
                      let accept = self.onConnection else { return connection.cancel() }
                accept(connection)
            }
            source.start(queue: .main)
        } catch {
            availability = Self.failure(error)
        }
    }

    private static func failure(_ error: Error) -> Availability {
        if let nw = error as? NWError, case .posix(.EADDRINUSE) = nw { return .portInUse }
        return .unavailable
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        let source = listener
        listener = nil  // Ignore late events from this listener even after another start().
        source?.cancel()
        availability = .stopped
    }
}
