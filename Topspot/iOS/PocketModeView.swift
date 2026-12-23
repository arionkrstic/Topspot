import SwiftUI
import UIKit

/// Pocket Mode (P1): an explicit, foreground-only fallback for when locked operation is
/// not available. It is not a lock. The phone stays unlocked; the screen is black and
/// as dim as the system allows, which still draws some power. Previous brightness and
/// auto-lock are restored when it ends for any reason the app can observe.
struct PocketModeView: View {
    let isCurrent: () -> Bool
    let onExit: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = PocketModeSession()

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
            .accessibilityAction(.escape) { exit() }
            // A deliberate gesture so a pocket does not end it by accident.
            .onLongPressGesture(minimumDuration: 1.5) { exit() }
            .onAppear(perform: enter)
            .onDisappear(perform: restore)
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { exit() }
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                leaveIfUnsafe()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
                leaveIfUnsafe()
            }
            // Unplugging a phone already below 10% need not change its battery level.
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
                leaveIfUnsafe()
            }
    }

    // GatewayView's foreground DeviceConditions owns battery monitoring. Check a fresh
    // reading on entry: UIKit does not replay an earlier heat or low-battery notification.
    private var conditions: PocketModeSession.Conditions {
        let device = UIDevice.current
        return .init(foreground: scenePhase == .active,
                     seriouslyHot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                     unplugged: device.batteryState == .unplugged, batteryLevel: device.batteryLevel)
    }

    private func enter() {
        // Presentation and appearance are separate callbacks. Recheck consent on entry.
        guard isCurrent() else { exit(); return }
        let current = PocketModeSession.Display(brightness: Double(UIScreen.main.brightness),
                                                idleTimerDisabled: UIApplication.shared.isIdleTimerDisabled)
        switch session.enter(under: conditions, display: current) {
        case .refused: exit()
        case .alreadyActive: break
        case .entered:
            UIScreen.main.brightness = 0
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    private func leaveIfUnsafe() {
        if !conditions.permitsPocketMode { exit() }
    }

    private func restore() {
        guard let previous = session.release() else { return }
        UIScreen.main.brightness = CGFloat(previous.brightness)
        UIApplication.shared.isIdleTimerDisabled = previous.idleTimerDisabled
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
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Label("Your iPhone stays unlocked", systemImage: "lock.open")
                        .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("The screen turns black and dims. Anyone holding this iPhone can still use it.")
                    Text("To leave, touch and hold the screen for 1.5 seconds, or use the VoiceOver activation or escape gesture.")
                    Button("Start Pocket Mode", action: onContinue)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Pocket Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel, action: onCancel) }
            }
        }
    }
}
