import Foundation

/// These values select a local presentation, not a Mac, an identity, or a credential.
/// Never use a session URL as authorization to start or modify a gateway.
enum GatewaySessionLink {
    static func url(_ id: UUID?) -> URL? {
        guard let id else { return nil }
        return URL(string: "topspot://session/" + id.uuidString.lowercased())
    }

    static func id(_ url: URL) -> UUID? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "topspot", c.host == "session",
              c.user == nil, c.password == nil, c.port == nil,
              c.query == nil, c.fragment == nil, c.percentEncodedPath.first == "/",
              let id = UUID(uuidString: String(c.percentEncodedPath.dropFirst())),
              Self.url(id)?.absoluteString == url.absoluteString else { return nil }
        return id
    }
}

/// A refresh can only read the *current* running process's view of an existing session.
/// A redelivered tap cannot spend the same ticket twice. Nothing survives process death.
struct GatewayRefreshGate {
    private(set) var session: UUID?
    private(set) var ticket: UUID?
    private var nextTapAt: TimeInterval = -.infinity
    private var expiry: TimeInterval = 0
    private var issued: TimeInterval = 0

    mutating func start(_ id: UUID) { self = .init(); session = id }

    mutating func issue(now: TimeInterval, span: TimeInterval) -> UUID? {
        ticket = nil
        guard session != nil, now.isFinite, span.isFinite, span > 0, (now + span).isFinite else { return nil }
        issued = now
        expiry = now + span
        let fresh = UUID()
        ticket = fresh
        return fresh
    }

    mutating func take(session: UUID, ticket: UUID, now: TimeInterval) -> Bool {
        guard self.session == session, self.ticket == ticket, now >= issued, now >= nextTapAt, now < expiry else { return false }
        self.ticket = nil
        nextTapAt = now + 5
        return true
    }

    mutating func end() { self = .init() }
}

/// An activity can outlive a control session. Keep the peer identity inside the app, and
/// rotate only its opaque display generation when control is lost, regained, or replaced.
struct GatewayControlEpoch<Peer: Equatable> {
    private var peer: Peer?
    private var authenticated = false
    mutating func changed(peer next: Peer?, authenticated flag: Bool) -> Bool {
        let verified = next != nil && flag
        guard next != peer || verified != authenticated else { return false }
        peer = next; authenticated = verified
        return true
    }
}
