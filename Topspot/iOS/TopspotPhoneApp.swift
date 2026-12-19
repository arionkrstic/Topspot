import SwiftUI

/// Status: not yet compiled on an Apple SDK.
@main
struct TopspotPhoneApp: App {
    @StateObject private var gateway = GatewayController()

    var body: some Scene {
        WindowGroup {
            GatewayView(gateway: gateway)
        }
    }
}
