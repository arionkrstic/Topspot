import AppKit
import SwiftUI
import TopspotCore

/// The menu bar panel. Status comes only from the session state; traffic figures come from
/// the controller's one-second demand samples.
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

            if client.status != .stopped {
                TrafficView(traffic: client.traffic)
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
            if let note = client.usbNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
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

/// Upload and download rates (bytes applications offered per second), bytes this session and
/// how long it has had Internet. Status: not yet compiled on an Apple SDK.
struct TrafficView: View {
    let traffic: TrafficSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 12) {
                Label(Self.rate(traffic.uplinkBytesPerSecond), systemImage: "arrow.up")
                Label(Self.rate(traffic.downlinkBytesPerSecond), systemImage: "arrow.down")
            }
            .font(.system(.callout, design: .monospaced))
            Text(sessionLine).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var sessionLine: String {
        var parts = ["This session: " + Self.bytes(traffic.sessionBytesUp) + " up, "
                     + Self.bytes(traffic.sessionBytesDown) + " down"]
        if let duration = traffic.connectedFor { parts.append("connected " + Self.duration(duration)) }
        return parts.joined(separator: " · ")
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .decimal)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0, bytesPerSecond < 1e18 else { return "0 B/s" }
        return bytes(UInt64(bytesPerSecond.rounded())) + "/s"
    }

    /// h:mm:ss, or m:ss under an hour.
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
