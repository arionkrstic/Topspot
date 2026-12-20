import AppKit
import SwiftUI
import TopspotCore
import TopspotSecurity

/// A failed Keychain read must not start device discovery with a temporary identity or
/// present saved phones as unpaired. Retry rereads the same store without resetting it.
@MainActor
private final class MacStartup: ObservableObject {
    enum State {
        case unavailable, missingIdentity, ready(ClientController)
    }
    @Published private(set) var state: State = .unavailable
    private let store: DeviceStore

    init(store: DeviceStore = KeychainDeviceStore(service: (Bundle.main.bundleIdentifier ?? "topspot") + ".keys")) {
        self.store = store
        retry()
    }

    func retry() {
        if case .ready = state { return }
        do {
            let saved = try MacStartupIdentity.load(from: store)
            state = .ready(ClientController(store: store, startup: saved))
        } catch MacStartupIdentity.Failure.missingIdentityWithPairedPhones {
            state = .missingIdentity
        } catch {
            state = .unavailable
        }
    }
}

@main
struct TopspotMacApp: App {
    @StateObject private var startup = MacStartup()

    var body: some Scene {
        MenuBarExtra {
            switch startup.state {
            case .ready(let client): MenuView(client: client)
            case .unavailable: unavailableMenu("Unlock your Mac, then retry. If this persists, check that this build has Keychain access.")
            case .missingIdentity: unavailableMenu("Paired iPhones are saved, but this Mac’s identity is missing. Your pairings haven’t been changed.")
            }
        } label: {
            if case .ready(let client) = startup.state {
                ClientStatusIcon(client: client)
            } else {
                Image(systemName: "lock.fill")
                    .accessibilityLabel("Topspot: saved identity unavailable")
            }
        }
        .menuBarExtraStyle(.window)
    }

    private func unavailableMenu(_ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Topspot can’t open its saved identity").font(.headline)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
            Button("Retry Keychain access") { startup.retry() }
            Button("Quit Topspot") { NSApplication.shared.terminate(nil) }
        }
        .padding(14)
        .frame(width: 300)
    }
}

private struct ClientStatusIcon: View {
    @ObservedObject var client: ClientController
    @ObservedObject private var routing: RouteTrial

    init(client: ClientController) {
        self.client = client
        self.routing = client.routing
    }

    var body: some View {
        let state = NativeMenuPresentation(profile: RouteTrial.profile, phase: routing.phase, session: client.status,
                                           proxyReady: client.menuRelayReady, cleanupUnverified: routing.cleanupUnverified,
                                          awaitingRecheck: routing.canRecheckInternet)
        Image(systemName: state.icon)
            .accessibilityLabel("Topspot: " + state.title)
    }
}
