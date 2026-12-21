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

    var body: some View {
        let presentation = StatusPresentation(client.status)
        let route = NativeMenuPresentation(phase: routing.phase, session: client.status,
                                          proxyReady: client.proxyIsUsable, cleanupUnverified: routing.cleanupUnverified,
                                          awaitingRecheck: routing.canRecheckInternet)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Topspot").font(.caption).foregroundStyle(.secondary)
                Label(route.title, systemImage: route.icon).font(.headline)
                    .accessibilityElement(children: .combine)
                if let relay = route.relay { Text(relay).font(.subheadline) }
                if routing.phase != .disconnected || routing.cleanupUnverified {
                    Text(routing.detail).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if presentation.tone == .problem {
                    Text([presentation.title, presentation.detail].compactMap { $0 }.joined(separator: ". "))
                        .font(.footnote)
                }
            }

            if let mismatch = StatusPresentation.transportMismatch(requested: client.mode, observed: client.status) {
                Text(mismatch).font(.caption)
            }
            if route.relay != nil { TrafficView(traffic: client.traffic) }
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Internet access", value: route.internet)
                LabeledContent("Mac networking", value: route.networking)
                // An HTTPS transaction can reuse a cached address. It is not an
                // independent proof of an ordinary, fresh DNS lookup.
                LabeledContent("System DNS", value: "Not separately tested")
                // Preserving a route plan is not a successful private Tailscale transaction.
                LabeledContent("Tailscale", value: "Not tested")
            }.font(.callout)

            if let code = client.pairingCode {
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

            if client.pairedPhones.isEmpty {
                Button("Pair an iPhone…") { client.startPairing() }
                    .disabled(!route.mayStart || client.pairingMode)
            } else {
                if route.mayStart && !client.availablePhones.isEmpty {
                    Picker("Paired iPhone", selection: $client.selectedPhone) {
                        ForEach(client.availablePhones, id: \.self) { phone in
                            Text(Self.phoneName(phone)).tag(Optional(phone))
                        }
                    }
                }
                if route.mayStart {
                    Text("Connect routes this Mac through your iPhone. To verify the route, Topspot checks Apple’s connectivity page or example.org.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect") { client.connect() }.keyboardShortcut(.defaultAction)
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
            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 9) {
                    if !client.pairedPhones.isEmpty {
                        Button("Pair another iPhone…") { client.startPairing() }
                            .disabled(!route.mayStart || client.pairingMode)
                    }
                    if routing.phase == .disconnected && !routing.detail.isEmpty && !routing.cleanupUnverified {
                        Text(routing.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Phone relay: " + (route.relay == nil ? presentation.title : "Ready"))
                        .font(.caption).foregroundStyle(.secondary)
                    if presentation.relayLinkReady && !client.proxyIsUsable {
                        Text(proxyDetail).font(.caption).foregroundStyle(.secondary)
                        if client.proxyAvailability.canRetry { Button("Retry local relay") { client.retryLocalProxy() } }
                    }
                    Button("Remove networking helper…") { confirmRemoval = true }
                        .disabled(!route.mayStart)
                        .confirmationDialog("Remove the Topspot networking helper from this Mac?",
                                            isPresented: $confirmRemoval, titleVisibility: .visible) {
                            Button("Remove helper", role: .destructive) { routing.remove() }
                            Button("Cancel", role: .cancel) {}
                        }
                    #if TOPSPOT_NATIVE_ROUTING
                    dnsControls
                    #endif
                    modeControls
                    pairedDevices
                    advancedTools
                }.padding(.top, 5)
            }
            Divider()
            Button("Quit Topspot") {
                client.disconnect()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(14)
        .frame(width: 320)
        .alert("Remove this iPhone?",
               isPresented: Binding(get: { phoneToRemove != nil }, set: { if !$0 { phoneToRemove = nil } }),
               presenting: phoneToRemove) { phone in
            Button("Remove", role: .destructive) {
                client.revoke(phone)
                phoneToRemove = nil
            }
            Button("Cancel", role: .cancel) { phoneToRemove = nil }
        } message: { phone in
            Text(Self.phoneName(phone) + " can no longer connect with this Mac, and a session with it ends now. "
                 + "To use it again, pair it again. You can also remove this Mac in Topspot on the iPhone.")
        }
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

    private var pairedDevices: some View {
        ForEach(client.pairedPhones, id: \.self) { phone in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(Self.phoneName(phone)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if client.pendingRemovals.contains(phone) {
                        Button("Retry removal") { client.revoke(phone) }.controlSize(.small)
                    } else {
                        Button("Remove…") { phoneToRemove = phone }
                            .controlSize(.small)
                            .accessibilityLabel("Remove " + Self.phoneName(phone))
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

    /// The short name the menu shows for a paired iPhone: a prefix of its key hash, never a
    /// device name.
    static func phoneName(_ phone: PeerID) -> String {
        "iPhone " + String(phone.raw.prefix(6))
    }
}

/// Upload and download rates (bytes applications offered per second), bytes this session and
/// how long the local relay has been connected (not proof of Internet access).
struct TrafficView: View {
    @ObservedObject var traffic: LiveValue<TrafficSummary>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 12) {
                Label(Self.rate(traffic.value.uplinkBytesPerSecond), systemImage: "arrow.up")
                Label(Self.rate(traffic.value.downlinkBytesPerSecond), systemImage: "arrow.down")
            }
            .font(.system(.callout, design: .monospaced))
            Text(sessionLine).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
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
