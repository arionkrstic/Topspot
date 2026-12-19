import SwiftUI
import UIKit

/// Pocket Mode (P1): an explicit, foreground-only fallback for when locked operation is
/// not available. It is not a lock. The phone stays unlocked; the screen is black and
/// as dim as the system allows, which still draws some power. Previous brightness and
/// auto-lock are restored when it ends for any reason the app can observe.
///
/// Status: not yet compiled on an Apple SDK; no energy measurement yet.
struct PocketModeView: View {
    let onExit: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var savedBrightness: CGFloat? = nil

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .accessibilityElement()
            .accessibilityLabel("Pocket Mode. Your iPhone is still unlocked.")
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Activate to leave Pocket Mode.")
            .accessibilityAction { exit() }
            // A deliberate gesture so a pocket does not end it by accident.
            .onLongPressGesture(minimumDuration: 1.5) { exit() }
            .onAppear(perform: enter)
            .onDisappear(perform: restore)
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { exit() }
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { exit() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
                let device = UIDevice.current
                if device.batteryState == .unplugged, device.batteryLevel >= 0, device.batteryLevel < 0.10 { exit() }
            }
    }

    private func enter() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func restore() {
        if let savedBrightness { UIScreen.main.brightness = savedBrightness }
        savedBrightness = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func exit() {
        restore()
        onExit()
    }
}

/// Shown before entering Pocket Mode, every time.
struct PocketModeWarning: View {
    let onContinue: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Pocket Mode").font(.title2.bold())
            Text("Your iPhone stays unlocked. The screen goes black and dim, and anyone holding it can use it. Hold the screen for a moment to leave.")
                .multilineTextAlignment(.center)
            Button("Start Pocket Mode", action: onContinue).buttonStyle(.borderedProminent)
            Button("Cancel", role: .cancel, action: onCancel)
        }
        .padding(24)
    }
}
