import SwiftUI
import TopspotCore

/// The menu bar panel. Status comes only from the session state.
/// Status: not yet compiled on an Apple SDK.
struct MenuView: View {
    @ObservedObject var client: ClientController

    var body: some View {
        let presentation = StatusPresentation(client.status)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title).font(.headline)
                if let detail = presentation.detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }

            if let code = client.pairingCode {
                Text(code).font(.system(.largeTitle, design: .monospaced))
                HStack {
                    Button("Codes match") { client.answerPairingCode(matches: true) }
                    Button("Don't match") { client.answerPairingCode(matches: false) }
                }
            } else if let message = client.pairingMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }

            Picker("Data", selection: Binding(get: { client.mode }, set: { client.select($0) })) {
                ForEach(DataMode.allCases, id: \.self) { mode in
                    Text(StatusPresentation.modeName(mode)).tag(mode)
                }
            }

            if client.pairedPhones.isEmpty {
                Button("Pair an iPhone…") { client.startPairing() }
            } else {
                Picker("iPhone", selection: $client.selectedPhone) {
                    ForEach(client.pairedPhones, id: \.self) { phone in
                        Text("iPhone " + String(phone.raw.prefix(6))).tag(Optional(phone))
                    }
                }
                HStack {
                    if client.status == .stopped || StatusPresentation(client.status).tone == .problem {
                        Button("Connect") { client.connect() }.keyboardShortcut(.defaultAction)
                    } else {
                        Button("Disconnect") { client.disconnect() }
                    }
                    Button("Pair another…") { client.startPairing() }
                }
            }

            Toggle("Keep Mac awake while connected", isOn: $client.keepAwakeEnabled)
            if let note = client.keepAwakeNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
            Text("Doesn't keep the Mac running with the lid closed. Never run a Mac in a closed bag.")
                .font(.caption).foregroundStyle(.secondary)

            Divider()
            Button("Copy diagnostics") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(client.exportTrace(), forType: .string)
            }
            Button("Quit Topspot") {
                client.disconnect()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}
