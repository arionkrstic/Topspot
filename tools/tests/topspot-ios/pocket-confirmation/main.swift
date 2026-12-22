// Compile the shipping consent policy and the actual foreground display lease. No UIKit side effects.
import Foundation

private let a = UUID(), b = UUID()
private var consent = PocketConsent()
private func request(_ origin: UUID?, _ live: UUID?, active: Bool = true) {
    consent.request(origin: origin, live: live, foreground: active)
}
private func displayed(_ req: PocketConsent.Request, live: UUID?, active: Bool = true) -> Bool {
    consent.permitsDisplay(req, live: live, foreground: active)
}

request(nil, nil); request(a, nil); request(a, b); request(a, a, active: false)
precondition(consent.ticket == nil, "No stale expansion, empty connection, or background presentation")

request(a, a)
private let first = consent.ticket!
precondition(!displayed(first, live: a), "PiP or manual entry is only a warning")
consent.cancel(first)
consent.confirm(first, live: a, foreground: true)
precondition(consent.ticket == nil && !displayed(first, live: a), "Late Continue after Cancel")

request(a, a)
private let second = consent.ticket!
consent.confirm(first, live: a, foreground: true)
consent.cancel(first)
precondition(second.id != first.id && consent.ticket == second && !displayed(second, live: a))
consent.confirm(second, live: b, foreground: true) // replacement before a view redraw
precondition(consent.ticket == nil && !displayed(second, live: b))

request(a, a)
private let third = consent.ticket!
consent.confirm(third, live: a, foreground: true)
precondition(displayed(third, live: a))
precondition(!displayed(third, live: nil) && !displayed(third, live: b))
precondition(!displayed(third, live: a, active: false))
private var lease = PocketModeSession()
private let previous = PocketModeSession.Display(brightness: 0.48, idleTimerDisabled: false)
precondition(lease.enter(under: .init(foreground: true, seriouslyHot: false, unplugged: false, batteryLevel: 1),
                         display: previous) == .entered)
consent.invalidate(live: nil, foreground: true)
precondition(consent.ticket == nil)
precondition(lease.release() == previous && lease.release() == nil)
consent.confirm(third, live: b, foreground: true)
precondition(!displayed(third, live: b), "The same Mac rejoining has a new live connection ID")

request(b, b)
private let fourth = consent.ticket!
consent.invalidate(live: b, foreground: true)
precondition(consent.ticket == fourth, "An ordinary refresh preserves the same live warning")
consent.invalidate(live: b, foreground: false)
consent.confirm(fourth, live: b, foreground: true)
precondition(!displayed(fourth, live: b), "Returning cannot silently restore consent")

PresentationFixture.check()
print("PiP restoration handlers, Pocket confirmation, replacement, cancellation, foreground, and display lease scenarios passed.")
