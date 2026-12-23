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
    @State private var showAdvanced = false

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
        let route = client.menuPresentation(routing)
        let names = client.phoneNames
        let showPairingTitle = client.pairingMode && !route.removingHelper
        VStack(alignment: .leading, spacing: 10) {
            Label(showPairingTitle ? "Pair an iPhone" : (route.verified ? "Internet verified" : route.title),
                  systemImage: showPairingTitle ? "iphone" : route.icon)
                .font(.headline).accessibilityAddTraits(.isHeader)
            if client.pairingMode {
                pairingControls
            } else {
                if let message = client.pairingMessage {
                    Text(message).font(.footnote)
                }
                if route.mayStart && client.availablePhones.count > 1 {
                    Picker("iPhone", selection: $client.selectedPhone) {
                        ForEach(client.availablePhones, id: \.self) { phone in
                            Text(names[phone] ?? "iPhone").tag(Optional(phone))
                        }
                    }
                } else if let phone = client.displayedPhone, let name = names[phone] {
                    LabeledContent("iPhone") {
                        Text(name).fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !client.availablePhones.isEmpty {
                    modeControls
                }
                if let path = route.relay {
                    LabeledContent("Active transport", value: path)
                    if !MacMenuProfile.routesSystemTraffic {
                        LabeledContent("SOCKS5 proxy") {
                            Text("127.0.0.1:" + String(LocalProxy.defaultPort)).textSelection(.enabled)
                        }
                    }
                    TrafficView(traffic: client.traffic)
                }
                if let message = sessionNotice(presentation, route: route) {
                    Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                connectionControls(route)
            }
            Divider()
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                ScrollView {
                    advanced(route, presentation, names)
                }.frame(height: 250)
            }
            Button("Quit Topspot") {
                client.disconnect()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(14)
        .frame(width: 340)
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
            if let hint = MacMenuProfile.pairingRadioHint(client.pairingBluetooth) {
                Text(hint).font(.footnote).fixedSize(horizontal: false, vertical: true)
            } else if let code = client.pairingCode {
                Text("Check that your iPhone shows the same code.")
                Text(code).font(.system(.largeTitle, design: .monospaced))
                    .accessibilityLabel(MacMenuProfile.pairingCodeLabel(code))
                HStack {
                    Button("Codes match") { client.answerPairingCode(matches: true) }
                    Button("Codes don’t match") { client.answerPairingCode(matches: false) }
                }
            } else if let message = client.pairingMessage {
                Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            // Escape cancels the exchange, never confirms or reports a mismatch.
            Button("Cancel pairing") { client.cancelPairing() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func pairingEntry(_ title: String, route: NativeMenuPresentation) -> some View {
        let hint = MacMenuProfile.pairingRadioHint(client.pairingBluetooth)
        return VStack(alignment: .leading, spacing: 4) {
            if route.mayStart && !client.pairingMode {
                if let hint {
                    Text(hint).font(.footnote).fixedSize(horizontal: false, vertical: true)
                } else if client.pairedPhones.isEmpty {
                    Text("Open Topspot on your iPhone and choose Pair a Mac.")
                        .font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(title) {
                guard client.menuPresentation(routing).mayStart, !client.pairingMode,
                      MacMenuProfile.pairingRadioHint(client.pairingBluetooth) == nil else { return }
                client.startPairing()
            }
            .disabled(!route.mayStart || client.pairingMode || hint != nil)
        }
    }

    private func connectionControls(_ route: NativeMenuPresentation) -> some View {
        Group {
            if route.mayStart {
                if client.pairedPhones.isEmpty {
                    pairingEntry("Pair an iPhone…", route: route)
                        .buttonStyle(.borderedProminent)
                } else if client.availablePhones.isEmpty {
                    Button("Review pending iPhone removal") { showAdvanced = true }
                    Text("Unlock your Mac, then retry removal in Advanced.").font(.caption)
                } else {
                    Text(MacMenuProfile.connectDisclosure)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect") { client.connect() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(!hasSelectedPhone)
                }
            }
            if routing.cleanupUnverified || (MacMenuProfile.routesSystemTraffic && !route.removingHelper &&
                   (route.mayRetry || routing.canRecheckInternet)) {
                if !routing.detail.isEmpty {
                    Text(routing.detail).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
            }
            if routing.canCheckRestoration && !route.removingHelper {
                Button("Check restoration") { routing.checkRestoration() }
            }
            if route.needsApproval {
                Button("Open Login Items in System Settings…") { routing.openSettings() }
            } else if routing.cleanupUnverified && !routing.canCheckRestoration {
                Text("Inspect this Mac’s network configuration in System Settings → Network.")
                    .font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            if let retry = availableRetry(route) {
                if retry == .listener {
                    Text(proxyDetail).font(.footnote)
                }
                Button(retry.title) {
                    // Recheck at action time; a handoff or removal can begin while the menu is open.
                    guard availableRetry(client.menuPresentation(routing)) == retry else { return }
                    switch retry {
                    case .listener: client.retryLocalProxy()
                    case .internetCheck, .route: routing.retry()
                    case .session: client.connect()
                    }
                }
                .disabled(retry == .session && !hasSelectedPhone)
            }
            if routing.phase != .disconnected || client.status != .stopped {
                Button("Disconnect") { client.disconnect() }
            }
        }
    }

    private var hasSelectedPhone: Bool {
        client.selectedPhone.map { client.availablePhones.contains($0) } ?? false
    }

    private func availableRetry(_ route: NativeMenuPresentation) -> MacMenuProfile.Retry? {
        MacMenuProfile.retry(route, session: client.status, cleanupUnverified: routing.cleanupUnverified,
            listenerRetry: !client.proxyIsUsable && client.proxyAvailability.canRetry,
            internetRecheck: routing.canRecheckInternet, routeRetry: routing.canRetryRoute)
    }

    private func advanced(_ route: NativeMenuPresentation, _ presentation: StatusPresentation,
                          _ names: [PeerID: String]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Connection details").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
            LabeledContent("Internet access", value: route.internet)
            LabeledContent("Mac networking", value: route.networking)
            LabeledContent("System DNS", value: "Not separately tested")
            LabeledContent("Tailscale", value: "Not tested")
            if MacMenuProfile.routesSystemTraffic && !routing.detail.isEmpty &&
                !routing.cleanupUnverified && !route.mayRetry && !routing.canRecheckInternet {
                Text(routing.detail).font(.caption).foregroundStyle(.secondary)
            }
            if route.relay != nil {
                TrafficView(traffic: client.traffic, totals: true)
            } else if presentation.relayLinkReady && !client.proxyAvailability.canRetry {
                Text(proxyDetail).font(.caption).foregroundStyle(.secondary)
            }
            #if TOPSPOT_NATIVE_ROUTING
            dnsControls
            Button("Remove networking helper…") { confirmRemoval = true }
                .disabled(!route.mayStart || client.pairingMode)
                .confirmationDialog("Remove the Topspot networking helper from this Mac?",
                                    isPresented: $confirmRemoval, titleVisibility: .visible) {
                    Button("Remove helper", role: .destructive) {
                        guard client.menuPresentation(routing).mayStart, !client.pairingMode else { return }
                        routing.remove()
                    }
                    .disabled(!route.mayStart || client.pairingMode)
                    Button("Cancel", role: .cancel) {}
                }
            #endif
            Divider()
            if !client.pairedPhones.isEmpty {
                Text("Paired iPhones").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                pairedDevices(names)
                pairingEntry("Pair another iPhone…", route: route)
                Divider()
            }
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
            Picker("Preferred transport", selection: Binding(get: { client.mode }, set: { client.select($0) })) {
                ForEach(DataMode.allCases, id: \.self) { mode in
                    Text(StatusPresentation.modeName(mode)).tag(mode)
                }
            }
            .pickerStyle(.menu)
            if let mismatch = StatusPresentation.transportMismatch(requested: client.mode, observed: client.status) {
                Text(mismatch).font(.caption)
            }
            if client.mode == .usbOnly, let note = client.usbNote {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func pairedDevices(_ names: [PeerID: String]) -> some View {
        ForEach(client.pairedPhones, id: \.self) { phone in
            let name = names[phone] ?? "iPhone"
            VStack(alignment: .leading, spacing: 4) {
                // A long alias (including a disambiguating suffix) gets the row's
                // full width; it never competes with the two management buttons.
                Text(name).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if client.pendingRemovals.contains(phone) {
                        Button("Retry removal") { client.revoke(phone) }.controlSize(.small)
                            .accessibilityLabel("Retry removal of " + name)
                    } else {
                        Button("Rename…") {
                            alias = client.phoneAliases[phone] ?? ""
                            phoneToRename = phone
                        }.controlSize(.small)
                        .accessibilityLabel("Rename " + name)
                        Button("Remove…") { phoneToRemove = phone }
                            .controlSize(.small)
                            .accessibilityLabel("Remove " + name)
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
            Text("Power & diagnostics").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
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

    private func sessionNotice(_ presentation: StatusPresentation, route: NativeMenuPresentation) -> String? {
        guard presentation.tone == .problem || presentation.tone == .warning else { return nil }
        switch client.status {
        case .permissionDenied:
            return MacMenuProfile.pairingRadioHint(.unauthorized)
        case .offline(.gatewayStopped):
            return "Open Topspot on your iPhone. If the relay is stopped, choose Start Relay before reconnecting."
        default: break
        }
        // If the header is already the problem, only repeat the actionable detail.
        // A surviving relay is not by itself evidence of a failed (or verified) Internet check.
        if case .controlRecovering(dataStillFlowing: .some, attempt: _) = client.status {
            return "Bluetooth control is reconnecting."
        }
        if route.title == presentation.title { return presentation.detail }
        return [presentation.title, presentation.detail].compactMap { $0 }.joined(separator: ". ")
    }

    private var proxyDetail: String {
        switch client.proxyAvailability {
        case .portInUse: return "Port \(String(LocalProxy.defaultPort)) is in use. Close the other listener, then retry."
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
                    .accessibilityLabel("Upload: " + Self.rate(traffic.value.uplinkBytesPerSecond))
                Label(Self.rate(traffic.value.downlinkBytesPerSecond), systemImage: "arrow.down")
                    .accessibilityLabel("Download: " + Self.rate(traffic.value.downlinkBytesPerSecond))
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

extension ClientController {
    /// The menu-bar icon and panel consume exactly the same projection. Their views observe
    /// the route object separately, since its changes aren't published by ClientController.
    func menuPresentation(_ routing: RouteTrial) -> NativeMenuPresentation {
        MacMenuProfile.present(phase: routing.phase, session: status, proxyReady: proxyIsUsable,
            cleanupUnverified: routing.cleanupUnverified, awaitingRecheck: routing.canRecheckInternet,
            listenerFailed: proxyAvailability.canRetry, removingHelper: routing.removing)
    }
}
