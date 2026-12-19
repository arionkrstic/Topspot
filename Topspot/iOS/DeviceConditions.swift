import Foundation
import UIKit

/// Battery and thermal readings for the gateway screen (D06), from the public
/// `ProcessInfo.thermalState` and `UIDevice` battery APIs. Reading them never keeps the
/// app running, and nothing here is recorded or sent anywhere.
///
/// Battery monitoring stays enabled once started; Pocket Mode relies on it too.
///
/// Status: not yet compiled on an Apple SDK.
@MainActor
final class DeviceConditions: ObservableObject {
    @Published private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    /// 0...1, or nil when iOS does not report a level (for example in the Simulator).
    @Published private(set) var batteryLevel: Float?
    @Published private(set) var batteryState: UIDevice.BatteryState = .unknown

    private let observers = ConditionObservers()

    /// Nonisolated so a view can create it in a `@StateObject` initializer.
    nonisolated init() {}

    func start() {
        guard observers.isEmpty else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        refresh()
        let names = [ProcessInfo.thermalStateDidChangeNotification,
                     UIDevice.batteryLevelDidChangeNotification,
                     UIDevice.batteryStateDidChangeNotification]
        for name in names {
            observers.add(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    /// One short warning, or nil when nothing needs attention.
    var thermalWarning: String? {
        switch thermalState {
        case .serious: return "Your iPhone is hot. Sharing may slow down. Move it somewhere cooler or stop Topspot."
        case .critical: return "Your iPhone is very hot. Stop Topspot and let it cool down."
        default: return nil
        }
    }

    var batteryWarning: String? {
        guard batteryState == .unplugged, let level = batteryLevel else { return nil }
        let percent = Int((level * 100).rounded())
        if level < 0.10 { return "Battery is at \(percent)%. Stop Topspot or connect power." }
        if level < 0.20 { return "Battery is at \(percent)%. Sharing a connection uses extra power." }
        return nil
    }

    private func refresh() {
        thermalState = ProcessInfo.processInfo.thermalState
        let device = UIDevice.current
        batteryState = device.batteryState
        batteryLevel = device.batteryLevel >= 0 ? device.batteryLevel : nil
    }
}

/// Removes its observers when released, so no isolated state is touched from `deinit`.
private final class ConditionObservers {
    private var tokens: [NSObjectProtocol] = []

    var isEmpty: Bool { tokens.isEmpty }

    func add(_ token: NSObjectProtocol) { tokens.append(token) }

    deinit {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
    }
}
