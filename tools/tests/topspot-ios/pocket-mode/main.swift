// swiftc Topspot/iOS/PocketModeSession.swift tools/tests/topspot-ios/pocket-mode/main.swift -o /tmp/topspot-pocket-test && /tmp/topspot-pocket-test
// Runs the actual platform-independent lease, not a mock of the SwiftUI view or a hardware test.
private typealias Session = PocketModeSession
private func conditions(active: Bool = true, hot: Bool = false,
                        unplugged: Bool = true, level: Float = 0.6) -> Session.Conditions {
    .init(foreground: active, seriouslyHot: hot, unplugged: unplugged, batteryLevel: level)
}

private let original = Session.Display(brightness: 0.72, idleTimerDisabled: true)
private let dimmed = Session.Display(brightness: 0, idleTimerDisabled: true)
private var session = Session()

for refused in [conditions(active: false), conditions(hot: true), conditions(level: 0.05)] {
    precondition(session.enter(under: refused, display: original) == .refused)
    precondition(session.release() == nil) // No setting changed on entry or dismissal.
}

for allowed in [conditions(level: 0.10), conditions(level: -1), conditions(unplugged: false, level: 0.05)] {
    precondition(allowed.permitsPocketMode)
}

for idle in [true, false] {
    let saved = Session.Display(brightness: 0.42, idleTimerDisabled: idle)
    precondition(session.enter(under: conditions(), display: saved) == .entered)
    precondition(session.enter(under: conditions(), display: dimmed) == .alreadyActive)
    precondition(!conditions(level: 0.02).permitsPocketMode)
    precondition(session.release() == saved)
    precondition(session.release() == nil) // Gesture/notification followed by onDisappear.
}

precondition(session.enter(under: conditions(), display: original) == .entered)
precondition(session.enter(under: conditions(hot: true), display: dimmed) == .refused)
precondition(session.release() == original)
print("Pocket Mode safety and display restoration passed.")
