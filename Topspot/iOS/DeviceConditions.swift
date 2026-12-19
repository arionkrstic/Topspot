import Foundation
import UIKit

/// Battery and thermal readings for the gateway screen (D06), from the public
/// `ProcessInfo.thermalState` and `UIDevice` battery APIs. Reading them never keeps the
/// app running, and nothing here is recorded or sent anywhere.
///
/// P2.5: the screen starts it when it appears or comes back to the foreground and stops it
/// in the background, where nothing shows it; a reading is published only when it changed.
/// This monitor also serves foreground Pocket Mode; it is the sole battery-monitor owner.
///
/// Status: not yet compiled on an Apple SDK.
@MainActor
final class DeviceConditions: ObservableObject {
    @Published private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    /// 0...1, or nil when iOS does not report a level (for example in the Simulator).
    @Published private(set) var batteryLevel: Float?
    @Published private(set) var batteryState: UIDevice.BatteryState = .unknown

    private let observers = ObserverTokens()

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

    func stop() {
        observers.removeAll()
        UIDevice.current.isBatteryMonitoringEnabled = false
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
        // Compared here, not with `assignIfChanged`: these are main-actor isolated, and a key
        // path to them from the nonisolated helper is refused by stricter compilers.
        let device = UIDevice.current
        let thermal = ProcessInfo.processInfo.thermalState
        let level: Float? = device.batteryLevel >= 0 ? device.batteryLevel : nil
        if thermal != thermalState { thermalState = thermal }
        if device.batteryState != batteryState { batteryState = device.batteryState }
        if level != batteryLevel { batteryLevel = level }
    }
}
