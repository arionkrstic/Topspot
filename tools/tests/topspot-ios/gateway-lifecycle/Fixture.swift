import Foundation

enum TraceEvent {
    case lifecycle(String)
    static let lifecycleNames = ["launch", "foreground", "background", "locked", "unlocked", "terminated"]
}

// Synthetic notification names only; UIKit delivery or suspension cannot be simulated here.
@MainActor
final class UIApplication {
    enum ApplicationState { case active, background }
    static let shared = UIApplication()
    var applicationState: ApplicationState = .background
    var isProtectedDataAvailable = false
    static let didFinishLaunchingNotification = Notification.Name("launch")
    static let willEnterForegroundNotification = Notification.Name("foreground")
    static let didEnterBackgroundNotification = Notification.Name("background")
    static let protectedDataWillBecomeUnavailableNotification = Notification.Name("locked")
    static let protectedDataDidBecomeAvailableNotification = Notification.Name("unlocked")
    static let willTerminateNotification = Notification.Name("terminated")
}

@main
enum Check {
    @MainActor static func main() {
        // GatewayController already recorded launch before starting the tracer.
        var events = ["launch"], times: [TimeInterval] = []
        let tracer = LifecycleTracer { event, time in
            if case .lifecycle(let name) = event { events.append(name); times.append(time) }
        }
        tracer.start()
        tracer.start()
        for name in ["launch", "locked", "background", "foreground", "locked", "foreground",
                     "unlocked", "unlocked", "background", "unlocked", "locked", "foreground",
                     "terminated", "terminated"] {
            NotificationCenter.default.post(name: Notification.Name(name), object: nil)
        }
        let expected = ["launch", "background", "locked", "foreground", "unlocked", "background",
                        "locked", "foreground", "terminated"]
        guard events == expected, zip(times, times.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            print("FAIL: wanted \(expected); got \(events)")
            exit(1)
        }
        print("PASS: repeated start; independent visibility/protection; single launch/termination; monotonic trace")
    }
}
