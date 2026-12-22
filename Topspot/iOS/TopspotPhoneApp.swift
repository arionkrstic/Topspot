import SwiftUI

/// Status: not yet compiled on an Apple SDK.
@main
struct TopspotPhoneApp: App {
    @StateObject private var gateway = GatewayController()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            GatewayView(gateway: gateway)
                // Observation only (W2.1): app and protected-data notifications into the
                // gateway trace. Idempotent.
                .onAppear { gateway.startLifecycleTrace() }
        }
        // Aggregate app visibility, independent of sheets, Pocket Mode and navigation.
        .onChange(of: phase) { _, phase in
            if phase == .background { gateway.enteredBackground() }
            if phase == .active { gateway.returnedToForeground() }
        }
    }
}
