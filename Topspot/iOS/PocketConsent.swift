import Foundation

/// One foreground presentation per explicit request. A fresh ticket prevents an old
/// warning's button or dismissal from acting on a newer warning, even for the same Mac.
struct PocketConsent {
    struct Request: Identifiable, Equatable {
        let id = UUID()
        let connection: UUID
    }
    private(set) var ticket: Request?
    private var confirmed = false

    mutating func request(origin: UUID?, live: UUID?, foreground: Bool) {
        guard ticket == nil, foreground, let origin, origin == live else { return }
        ticket = Request(connection: origin)
        confirmed = false
    }

    func isCurrent(_ request: Request, live: UUID?, foreground: Bool) -> Bool {
        ticket == request && request.connection == live && foreground
    }

    func permitsDisplay(_ request: Request, live: UUID?, foreground: Bool) -> Bool {
        confirmed && isCurrent(request, live: live, foreground: foreground)
    }

    mutating func confirm(_ request: Request, live: UUID?, foreground: Bool) {
        guard isCurrent(request, live: live, foreground: foreground) else {
            cancel(request)
            return
        }
        confirmed = true
    }

    mutating func cancel(_ request: Request) {
        guard ticket == request else { return }
        ticket = nil
        confirmed = false
    }

    mutating func invalidate(live: UUID?, foreground: Bool) {
        if let ticket, !isCurrent(ticket, live: live, foreground: foreground) { cancel(ticket) }
    }
}
