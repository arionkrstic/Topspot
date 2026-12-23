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
    struct Ticket {
        let id = UUID()
        fileprivate let session: UUID, issued: TimeInterval, expiry: TimeInterval

        fileprivate func matches(_ id: UUID, at now: TimeInterval) -> Bool {
            self.id == id && now >= issued && now < expiry
        }
    }

    private(set) var session: UUID?
    private var submitted: Ticket?
    private var submitting: Ticket?
    private var nextTapAt: TimeInterval = -.infinity

    mutating func start(_ id: UUID) { self = .init(); session = id }

    /// Preparing an observation for the coalescing queue must not retire the card
    /// already visible in the widget. Its expiry is still measured from observation time.
    func prepare(now: TimeInterval, span: TimeInterval) -> Ticket? {
        guard let session, now.isFinite, span.isFinite, span > 0, (now + span).isFinite else { return nil }
        return Ticket(session: session, issued: now, expiry: now + span)
    }

    /// During an asynchronous SDK update, either the last submitted card or the
    /// in-flight card may be visible. Never accept a merely queued ticket.
    mutating func beginSubmission(_ ticket: Ticket?) {
        submitting = ticket?.session == session ? ticket : nil
    }

    mutating func finishSubmission(for generation: UUID) {
        guard generation == session else { return }
        // The in-flight ticket may have already been spent; do not re-arm it.
        submitted = submitting
        submitting = nil
    }

    mutating func take(session: UUID, ticket: UUID, now: TimeInterval) -> Bool {
        guard self.session == session, now >= nextTapAt else { return false }
        if submitted?.matches(ticket, at: now) == true { submitted = nil }
        else if submitting?.matches(ticket, at: now) == true { submitting = nil }
        else { return false }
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
