// Deliberately not a Network.framework replacement. Compile just the production
// stream-registration and greeting functions with a post-greeting sentinel sink. No
// listener, CONNECT operation, host name resolution, credential or remote socket exists.
import Foundation

// PRODUCTION GREETING CONSTANTS

enum PassthroughProtocol { static let identifier = "fixture" }

final class SOCKS5Server: @unchecked Sendable {
    struct Configuration { let maxSessions: Int; let handshakeTimeout: TimeInterval }
    let configuration: Configuration
    init(handshakeTimeout: TimeInterval = 0.5) {
        configuration = Configuration(maxSessions: 4, handshakeTimeout: handshakeTimeout)
    }
    let queue = DispatchQueue(label: "fixture.greeting.work", attributes: .concurrent)
    fileprivate let stateQueue = DispatchQueue(label: "fixture.greeting.state")
    fileprivate var isRunning = true
    fileprivate var sessions = [ObjectIdentifier: Session]()
    // Topspot configures no extra SOCKS credentials inside its already-paired, encrypted mux.
    // This is an in-memory, post-authentication transport fixture, not an exposed listener.
    let requiresAuth = false
    private var requestPrefixes: [Data] = []
    var prefixes: [Data] { stateQueue.sync { requestPrefixes } }
    func consumed(_ bytes: Data) { stateQueue.sync { requestPrefixes.append(bytes) } }

    // PRODUCTION REGISTRATION
}

private final class Session: @unchecked Sendable {
    private let server: SOCKS5Server
    private let client: ByteStream
    private let queue: DispatchQueue
    private var closed = false
    private var handshakeTimer: DispatchSourceTimer?

    // PRODUCTION START, READ, WRITE AND GREETING

    private func readAuth() { preconditionFailure("unexpected credential path") }

    // Stop at the request boundary. These 2 synthetic bytes prove the greeting did
    // not consume post-greeting bytes; no CONNECT reply is synthesized here.
    private func readRequest() {
        self.handshakeDone()
        read(2) { [self] bytes in server.consumed(bytes) }
    }

    // No Network objects are present to clean up; the production removal method,
    // stream cancellation and handshake timer are used, not a mocked reply.
    fileprivate func close(reason: String) {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            client.onTerminated = nil
            client.cancel()
            handshakeDone()
            server.remove(self)
        }
    }
}
