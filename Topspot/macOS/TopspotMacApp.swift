import SwiftUI
import TopspotCore

/// Status: not yet compiled on an Apple SDK.
@main
struct TopspotMacApp: App {
    @StateObject private var client = ClientController()

    var body: some Scene {
        MenuBarExtra {
            MenuView(client: client)
        } label: {
            Image(systemName: StatusPresentation(client.status).hasInternet ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
        }
        .menuBarExtraStyle(.window)
    }
}
