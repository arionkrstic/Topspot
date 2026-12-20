import Foundation
import TopspotCore
import UIKit

/// W2.1: reports the gateway app's lifecycle as `TraceEvent.lifecycle` entries so a
/// locked-screen trial can tell a suspended process from a broken radio path.
///
/// Observation only. It starts no background task, holds no assertion, plays nothing,
/// requests no location and sends nothing over any link: it never extends execution and
/// has no keepalive behavior of any kind. Notifications that arrive while the process
/// is suspended are not delivered, so a gap in this trace is itself the evidence; iOS
/// posts no notification for suspension, so "suspended" is never reported from here.
///
/// Mapping (every name is in `TraceEvent.lifecycleNames`):
/// - GatewayController initialization → "launch" (recorded by the controller, not observed twice)
/// - `willEnterForegroundNotification` → "foreground"
/// - `didEnterBackgroundNotification` → "background"
/// - `protectedDataWillBecomeUnavailableNotification` → "locked". Posted shortly after
///   the device locks, and only when a passcode is set; without one, a lock is not seen.
/// - `protectedDataDidBecomeAvailableNotification` → "unlocked"
/// - `willTerminateNotification` → "terminated" (not delivered when a suspended app is
///   ended by the system)
///
/// Times are `ProcessInfo.systemUptime`, the same monotonic clock `TraceRecorder` uses.
///
/// `GatewayController.startLifecycleTrace()` wires it into the gateway's trace; the
/// controller records "launch" itself when it is created, since the app's first scene
/// appears after `didFinishLaunchingNotification` has been posted.
///
/// Status: not yet compiled on an Apple SDK.
@MainActor
final class LifecycleTracer {
    typealias Report = (TraceEvent, TimeInterval) -> Void

    private static let mapping: [(Notification.Name, String)] = [
        (UIApplication.willEnterForegroundNotification, "foreground"),
        (UIApplication.didEnterBackgroundNotification, "background"),
        (UIApplication.protectedDataWillBecomeUnavailableNotification, "locked"),
        (UIApplication.protectedDataDidBecomeAvailableNotification, "unlocked"),
        (UIApplication.willTerminateNotification, "terminated"),
    ]

    private let report: Report
    private let tokens = ObserverTokens()
    // Scene visibility and protected-data availability are independent. A background
    // notification between two lock notifications does not make the latter a second lock.
    private var visibility: String?
    private var protection: String?
    private var terminated = false

    init(report: @escaping Report) { self.report = report }

    /// Begins observing and reports the current state once: "foreground" or
    /// "background", then "locked" if protected data is unavailable now.
    func start() {
        guard tokens.isEmpty else { return }
        for (name, lifecycle) in Self.mapping {
            tokens.add(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.emit(lifecycle) }
            })
        }
        let application = UIApplication.shared
        emit(application.applicationState == .background ? "background" : "foreground")
        if !application.isProtectedDataAvailable { emit("locked") }
    }

    private func emit(_ name: String) {
        assert(TraceEvent.lifecycleNames.contains(name), "lifecycle name outside the trace vocabulary")
        guard !terminated else { return }
        switch name {
        case "foreground", "background":
            guard visibility != name else { return }
            visibility = name
        case "locked", "unlocked":
            guard protection != name else { return }
            protection = name
        case "terminated":
            terminated = true
        default: return
        }
        report(.lifecycle(name), ProcessInfo.processInfo.systemUptime)
    }
}

/// Holds observer tokens and removes them when released, so an owner that is dropped
/// without `stop()` leaves no observers behind and no isolated state is touched from its
/// `deinit` (`LifecycleTracer`, `DeviceConditions`).
final class ObserverTokens {
    private var tokens: [NSObjectProtocol] = []

    var isEmpty: Bool { tokens.isEmpty }

    func add(_ token: NSObjectProtocol) { tokens.append(token) }

    func removeAll() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
    }

    deinit { removeAll() }
}
