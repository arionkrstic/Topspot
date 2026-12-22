import AppKit
import SwiftUI
import TopspotCore

/// The menu bar panel. Route verification and the relay have separate evidence; rates come from
/// the controller's demand samples (1 s, 4 s while idle). Only `TrafficView` observes them
/// (P2.5), so a sample never re-renders the rest of the menu or the menu bar label.
struct MenuView: View {
    @ObservedObject var client: ClientController
    @ObservedObject private var routing: RouteTrial
    @State private var confirmRemoval = false

    init(client: ClientController) {
        self.client = client
        self.routing = client.routing
    }

    /// The paired iPhone whose removal is waiting for confirmation (N1.5).
    @State private var phoneToRemove: PeerID?
    @State private var phoneToRename: PeerID?
    @State private var alias = ""

    var body: some View {
        let presentation = StatusPresentation(client.status)
        let route = NativeMenuPresentation(phase: routing.phase, session: client.status,
                                          proxyReady: client.proxyIsUsable, cleanupUnverified: routing.cleanupUnverified,
                                          awaitingRecheck: routing.canRecheckInternet)
        let names = client.phoneNames
        VStack(alignment: .leading, spacing: 10) {
            Label(route.verified ? "Internet verified" : route.title, systemImage: route.icon)
                .font(.headline).accessibilityElement(children: .combine)
            if !client.pairingMode {
                if route.mayStart && client.availablePhones.count > 1 {
                    Picker("iPhone", selection: $client.selectedPhone) {
                        ForEach(client.availablePhones, id: \.self) { phone in
                            Text(names[phone] ?? "iPhone").tag(Optional(phone))
                        }
                    }
                } else if let phone = client.displayedPhone, let name = names[phone] {
                    Text([name, route.relay].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(2).truncationMode(.middle)
                }
            }
            if route.relay != nil { TrafficView(traffic: client.traffic) }
            if routing.cleanupUnverified || route.mayRetry || routing.canRecheckInternet {
                Text(routing.detail).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            if presentation.tone == .problem {
                Text([presentation.title, presentation.detail].compactMap { $0 }.joined(separator: ". "))
                    .font(.footnote)
            }

            pairingControls
            connectionControls(route, presentation)
            Divider()
            DisclosureGroup("Advanced") {
                ScrollView {
                    advanced(route, presentation, names)
                }.frame(height: 280)
            }
            Button("Quit Topspot") {
                client.disconnect()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(14)
        .frame(width: 320)
        .alert("Name on this Mac", isPresented: Binding(
            get: { phoneToRename != nil }, set: { if !$0 { phoneToRename = nil } }),
            presenting: phoneToRename) { phone in
            TextField("iPhone", text: $alias)
            Button("Save") { client.rename(phone, to: alias) }
                .disabled(!alias.isEmpty && PhoneLabels.clean(alias) == nil)
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Saved locally, not shared with the phone. Leave blank to reset.")
        }
        .alert("Remove this iPhone?",
               isPresented: Binding(get: { phoneToRemove != nil }, set: { if !$0 { phoneToRemove = nil } }),
               presenting: phoneToRemove) { phone in
            Button("Remove", role: .destructive) {
                client.revoke(phone)
                phoneToRemove = nil
            }
            Button("Cancel", role: .cancel) { phoneToRemove = nil }
        } message: { phone in
            Text((names[phone] ?? "iPhone") + " can no longer connect with this Mac, and a session with it ends now. "
                 + "To use it again, pair it again. You can also remove this Mac in Topspot on the iPhone.")
        }
    }

    private var pairingControls: some View {
        Group {
            if let code = client.pairingCode {
                Text("Check that your iPhone shows the same code.")
                Text(code).font(.system(.largeTitle, design: .monospaced))
                HStack {
                    Button("Codes match") { client.answerPairingCode(matches: true) }
                    Button("Don't match") { client.answerPairingCode(matches: false) }
                }
            } else if let message = client.pairingMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            // R1: a pairing still looking for an iPhone can be stopped (it also ends on its own).
            if client.pairingMode && client.pairingCode == nil {
                Button("Cancel pairing") { client.cancelPairing() }
            }
        }
    }

    private func connectionControls(_ route: NativeMenuPresentation, _ presentation: StatusPresentation) -> some View {
        Group {
            if route.mayStart && !client.pairingMode {
                if client.pairedPhones.isEmpty {
                    Button("Pair an iPhone…") { client.startPairing() }
                } else if client.availablePhones.isEmpty {
                    Text("Retry iPhone removal in Advanced.")
                } else {
                    Text("Connect routes this Mac through your iPhone. Topspot periodically checks Apple’s connectivity page or example.org while connected.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect") { client.connect() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(client.selectedPhone.map { !client.availablePhones.contains($0) } ?? true)
                }
            }
            if routing.cleanupUnverified {
                Button("Check restoration") { routing.checkRestoration() }
            }
            if route.needsApproval || routing.cleanupUnverified {
                Button("Open System Settings") { routing.openSettings() }
            }
            if routing.canRecheckInternet && !routing.cleanupUnverified {
                Button("Check Internet again") { routing.retry() }
            }
            if route.mayRetry {
                Button(route.needsApproval ? "I’ve approved it. Retry" : "Retry connection") {
                    if client.status == .stopped || presentation.tone == .problem { client.connect() }
                    else { routing.retry() }
                }
            }
            if routing.phase != .disconnected || routing.cleanupUnverified || client.status != .stopped {
                Button("Disconnect") { client.disconnect() }
            }
        }
    }

    private func advanced(_ route: NativeMenuPresentation, _ presentation: StatusPresentation,
                          _ names: [PeerID: String]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            LabeledContent("Internet access", value: route.internet)
            LabeledContent("Mac networking", value: route.networking)
            LabeledContent("System DNS", value: "Not separately tested")
            LabeledContent("Tailscale", value: "Not tested")
            if let mismatch = StatusPresentation.transportMismatch(requested: client.mode, observed: client.status) {
                Text(mismatch).font(.caption)
            }
            if !routing.detail.isEmpty && !routing.cleanupUnverified && !route.mayRetry && !routing.canRecheckInternet {
                Text(routing.detail).font(.caption).foregroundStyle(.secondary)
            }
            Text("Phone relay: " + (route.relay == nil ? presentation.title : "Ready"))
                .font(.caption).foregroundStyle(.secondary)
            if route.relay != nil { TrafficView(traffic: client.traffic, totals: true) }
            if presentation.relayLinkReady && !client.proxyIsUsable {
                Text(proxyDetail).font(.caption).foregroundStyle(.secondary)
                if client.proxyAvailability.canRetry { Button("Retry local relay") { client.retryLocalProxy() } }
            }
            Divider()
            modeControls
            #if TOPSPOT_NATIVE_ROUTING
            dnsControls
            #endif
            Button("Remove networking helper…") { confirmRemoval = true }
                .disabled(!route.mayStart)
                .confirmationDialog("Remove the Topspot networking helper from this Mac?",
                                    isPresented: $confirmRemoval, titleVisibility: .visible) {
                    Button("Remove helper", role: .destructive) { routing.remove() }
                    Button("Cancel", role: .cancel) {}
                }
            Divider()
            if !client.pairedPhones.isEmpty {
                Button("Pair another iPhone…") { client.startPairing() }
                    .disabled(!route.mayStart || client.pairingMode)
            }
            pairedDevices(names)
            advancedTools
        }.padding(.top, 5)
    }

    #if TOPSPOT_NATIVE_ROUTING
    private var dnsControls: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Use Cloudflare IPv6 DNS via phone", isOn: $routing.useCloudflareIPv6DNS)
            Text("Off by default. Sends normal unencrypted DNS to Cloudflare via your phone instead of the phone’s default DNS. Active VPN DNS takes precedence. Takes effect on the next connection.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    #endif

    private var modeControls: some View {
        VStack(alignment: .leading) {
            Picker("Preferred link", selection: Binding(get: { client.mode }, set: { client.select($0) })) {
                ForEach(DataMode.allCases, id: \.self) { mode in
                    Text(StatusPresentation.modeName(mode)).tag(mode)
                }
            }
            if let note = client.usbNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func pairedDevices(_ names: [PeerID: String]) -> some View {
        ForEach(client.pairedPhones, id: \.self) { phone in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(names[phone] ?? "iPhone").lineLimit(2).truncationMode(.middle)
                    Spacer()
                    if client.pendingRemovals.contains(phone) {
                        Button("Retry removal") { client.revoke(phone) }.controlSize(.small)
                    } else {
                        Button("Rename…") {
                            alias = client.phoneAliases[phone] ?? ""
                            phoneToRename = phone
                        }.controlSize(.small)
                        Button("Remove…") { phoneToRemove = phone }
                            .controlSize(.small)
                            .accessibilityLabel("Remove " + (names[phone] ?? "iPhone"))
                    }
                }
                if client.pendingRemovals.contains(phone) {
                    Text("Blocked until Topspot quits. Keychain removal failed; unlock your Mac and retry.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var advancedTools: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Keep Mac awake while connected", isOn: $client.keepAwakeEnabled)
            if let note = client.keepAwakeNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
            Text("Doesn't keep the Mac running with the lid closed. Never run a Mac in a closed bag.")
                .font(.caption).foregroundStyle(.secondary)

            Divider()
            // N1.5: what the export holds and where the clipboard may take it, shown before
            // the user copies (matches the iPhone's Share diagnostics note).
            Text("Copies this Mac's connection timeline, with no websites, addresses or device identifiers; Universal Clipboard may pass it to your other Apple devices.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Copy diagnostics") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(client.exportTrace(), forType: .string)
            }
        }
    }

    private var proxyDetail: String {
        switch client.proxyAvailability {
        case .portInUse: return "Port \(LocalProxy.defaultPort) is in use. Close the other listener, then retry."
        case .unavailable: return "Apps cannot use the local proxy. Retry its listener."
        case .starting: return "Opening the loopback port for apps."
        case .stopped, .ready: return "Waiting for the local proxy."
        }
    }

}

/// Upload and download rates (bytes applications offered per second), bytes this session and
/// how long the local relay has been connected (not proof of Internet access).
struct TrafficView: View {
    @ObservedObject var traffic: LiveValue<TrafficSummary>
    var totals = false

    var body: some View {
        if totals {
            Text(sessionLine).font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 12) {
                Label(Self.rate(traffic.value.uplinkBytesPerSecond), systemImage: "arrow.up")
                Label(Self.rate(traffic.value.downlinkBytesPerSecond), systemImage: "arrow.down")
            }
            .font(.system(.callout, design: .monospaced))
            .accessibilityElement(children: .combine)
        }
    }

    private var sessionLine: String {
        var parts = ["This session: " + Self.bytes(traffic.value.sessionBytesUp) + " up, "
                     + Self.bytes(traffic.value.sessionBytesDown) + " down"]
        if let duration = traffic.value.connectedFor, let elapsed = StatusPresentation.elapsed(duration) { parts.append("relay connected " + elapsed) }
        return parts.joined(separator: " · ")
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .decimal)
    }

    static func rate(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, let rate = StatusPresentation.measuredBytesPerSecond(bytesPerSecond) else {
            return "Not measured"
        }
        return rate == 0 ? "0 B/s" : bytes(UInt64(rate)) + "/s"
    }
}
