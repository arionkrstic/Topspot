// Separate the display lease from UIKit so its exact entry and restoration rules can
// be exercised without changing a real phone's brightness or idle-timer settings.
struct PocketModeSession {
    struct Display: Equatable {
        let brightness: Double
        let idleTimerDisabled: Bool
    }

    struct Conditions {
        let foreground: Bool
        let seriouslyHot: Bool
        let unplugged: Bool
        let batteryLevel: Float // UIKit reports -1 when the level is unknown.

        var permitsPocketMode: Bool {
            foreground && !seriouslyHot && !(unplugged && batteryLevel >= 0 && batteryLevel < 0.10)
        }
    }

    enum Entry: Equatable { case refused, alreadyActive, entered }
    private var original: Display?

    mutating func enter(under conditions: Conditions, display: Display) -> Entry {
        guard conditions.permitsPocketMode else { return .refused }
        guard original == nil else { return .alreadyActive }
        original = display
        return .entered
    }

    mutating func release() -> Display? {
        defer { original = nil }
        return original
    }
}
