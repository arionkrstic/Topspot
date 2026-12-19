import SwiftUI
import TopspotCore

/// Status: not yet compiled on an Apple SDK.
struct GatewayView: View {
    @ObservedObject var gateway: GatewayController
    @State private var showPocketWarning = false
    @State private var pocketMode = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Status", value: describe(gateway.status))
                    LabeledContent("Cellular", value: gateway.cellularAvailable ? "Available" : "Unavailable")
                    if gateway.running {
                        Button("Stop", role: .destructive) { gateway.stop() }
                    } else {
                        Button("Start") { gateway.start() }
                    }
                }
                Section("Pairing") {
                    if let code = gateway.pairingCode {
                        Text(code).font(.system(.largeTitle, design: .monospaced))
                        Button("Codes match") { gateway.answerPairingCode(matches: true) }
                        Button("Don't match", role: .destructive) { gateway.answerPairingCode(matches: false) }
                    } else {
                        Button("Pair a Mac") { gateway.openPairingWindow() }
                    }
                    if let message = gateway.pairingMessage { Text(message).font(.footnote) }
                }
                Section("Paired Macs") {
                    ForEach(gateway.pairedClients, id: \.self) { client in
                        Text("Mac " + String(client.raw.prefix(6)))
                            .swipeActions { Button("Remove", role: .destructive) { gateway.revoke(client) } }
                    }
                }
                Section {
                    Button("Pocket Mode…") { showPocketWarning = true }
                }
            }
            .navigationTitle("Topspot")
        }
        .sheet(isPresented: $showPocketWarning) {
            PocketModeWarning(onContinue: { showPocketWarning = false; pocketMode = true },
                              onCancel: { showPocketWarning = false })
        }
        .fullScreenCover(isPresented: $pocketMode) {
            PocketModeView { pocketMode = false }
        }
    }

    private func describe(_ status: GatewaySessionStatus) -> String {
        switch status {
        case .stopped: return "Stopped"
        case .waitingForClient: return "Waiting for your Mac"
        case .authenticating: return "Verifying a Mac"
        case .clientConnected: return "Mac connected over Bluetooth, no data yet"
        case .serving(_, let kind): return "Serving over " + StatusPresentation.name(kind)
        case .controlRecovering: return "Reconnecting Bluetooth"
        }
    }
}
