import SwiftUI

/// Status: not yet compiled on an Apple SDK.
@main
struct TopspotPhoneApp: App {
    @StateObject private var gateway = GatewayController()

    var body: some Scene {
        WindowGroup {
            GatewayView(gateway: gateway)
                // Observation only (W2.1): app and protected-data notifications into the
                // gateway trace. Idempotent.
                .onAppear { gateway.startLifecycleTrace() }
        }
    }
}
