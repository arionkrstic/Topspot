import SwiftUI
import UIKit
import TopspotCore

/// The gateway screen (D06): Start/Stop, who is connected and over which link, Bluetooth
/// control, cellular, traffic, battery and heat, paired Macs and removal, Pocket Mode and
/// a diagnostics export the user chooses to share. Small and native on purpose.
struct GatewayView: View {
    @ObservedObject var gateway: GatewayController
    @StateObject private var conditions = DeviceConditions()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("topspot.introSeen") private var introSeen = false
    @State private var showIntro = false
    @State private var pocket = PocketConsent()
    #if TOPSPOT_TRAFFIC_PIP
    @StateObject private var monitor = TrafficPiP()
    @State private var monitorConnectionID: UUID?

    private func stopMonitor() {
        monitorConnectionID = nil
        _ = monitor.consumeRestore(active: false, running: false)
        monitor.stop()
    }

    private func startMonitor(for origin: UUID?) {
        guard !monitor.open, let origin, origin == gateway.pocketConnection else { return }
        monitor.start(gateway)
        monitorConnectionID = monitor.open ? origin : nil
    }

    private func restorePocket() {
        let origin = monitorConnectionID
        let sameConnection = origin != nil && origin == gateway.pocketConnection
        guard monitor.consumeRestore(active: scenePhase == .active, running: sameConnection) else { return }
        monitorConnectionID = nil
        pocket.request(origin: origin, live: gateway.pocketConnection, foreground: scenePhase == .active)
    }
    #endif
    private struct SessionRequest: Identifiable { let id: UUID }
    @State private var requestedSession: SessionRequest?
    @State private var confirmStop = false
    @State private var pendingRemoval: PeerID? = nil

    var body: some View {
        NavigationStack {
            List {
                if gateway.storageUnavailable {
                    storageSection
                } else {
                    if gateway.running || !gateway.pairedClients.isEmpty { statusSection }
                    warningsSection
                    pairingSection
                    if gateway.running { displaySection }
                }
                Section("Details & help") {
                    if !gateway.storageUnavailable {
                        NavigationLink("Connection details") {
                            GatewayDetails(gateway: gateway, sessionID: nil)
                                .navigationTitle("Connection details")
                        }
                    }
                    NavigationLink("Diagnostics") { DiagnosticsView(gateway: gateway) }
                    Button("How Topspot works") { showIntro = true }
                }
            }
            .navigationTitle("Topspot")
            .sheet(isPresented: $showIntro) {
                IntroView { introSeen = true; showIntro = false }
            }
            .confirmationDialog("Remove this Mac?", isPresented: removalPresented, titleVisibility: .visible,
                                presenting: pendingRemoval) { client in
                Button("Remove", role: .destructive) { gateway.revoke(client) }
            } message: { client in
                Text("Removing \(Self.label(client)) ends its access. It must pair again to use this iPhone.")
            }
        }
        #if TOPSPOT_TRAFFIC_PIP
        .onChange(of: monitor.open) { _, open in if !open { restorePocket() } }
        .onChange(of: monitor.restore) { _, restore in if restore { restorePocket() } }
        .onChange(of: scenePhase) { _, phase in if phase == .active { restorePocket() } }
        #endif
        .onChange(of: gateway.pocketConnection) { _, live in
            pocket.invalidate(live: live, foreground: scenePhase == .active)
            #if TOPSPOT_TRAFFIC_PIP
            if let origin = monitorConnectionID, origin != live { stopMonitor() }
            #endif
        }
        .onOpenURL { url in
            guard let id = GatewaySessionLink.id(url) else { return }
            requestedSession = SessionRequest(id: id)
        }
        .sheet(item: $requestedSession) { request in
            NavigationStack {
                GatewayDetails(gateway: gateway, sessionID: request.id)
                    .navigationTitle("Session details")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { requestedSession = nil } } }
            }
        }
        // Keep warning and dimmed display inside one ticketed presentation. No
        // dismissal callback can grant consent or reopen a cover after cancellation.
        .fullScreenCover(item: pocketPresentation) { request in
            PocketPresentationView(request: request, pocket: $pocket, gateway: gateway)
        }
        .onAppear {
            conditions.start()
            if !introSeen { showIntro = true }
        }
        // P2.5: battery and heat readings only redraw this screen while it can be seen.
        .onChange(of: scenePhase) { _, phase in
            pocket.invalidate(live: gateway.pocketConnection, foreground: phase == .active)
            if phase == .active { conditions.start() } else if phase == .background { conditions.stop() }
        }
    }

    // MARK: Sections

    private var statusSection: some View {
        Section {
            RelayHeadline(gateway: gateway)
            if gateway.running {
                Button("Stop Relay…", role: .destructive) { confirmStop = true }
                    .confirmationDialog("Stop the relay and disconnect your Mac?", isPresented: $confirmStop, titleVisibility: .visible) {
                        Button("Stop Relay", role: .destructive) { gateway.stop() }
                        Button("Cancel", role: .cancel) {}
                    }
            } else if gateway.bluetooth == .poweredOn {
                Button { gateway.start() } label: { Label("Start Relay", systemImage: "play.fill") }
            }
        } header: {
            Text("iPhone relay")
        } footer: {
            if gateway.running { Text("Keep Topspot open. Locking this iPhone or switching apps may pause sharing.") }
        }
    }

    @ViewBuilder
    private var displaySection: some View {
        let origin = gateway.pocketConnection // Capture the connection represented by these buttons.
        if let origin {
            Section {
                Button("Pocket Mode…") {
                    guard origin == gateway.pocketConnection else { return }
                    #if TOPSPOT_TRAFFIC_PIP
                    stopMonitor()
                    #endif
                    pocket.request(origin: origin, live: gateway.pocketConnection, foreground: scenePhase == .active)
                }
                #if TOPSPOT_TRAFFIC_PIP
                if monitor.open {
                    TrafficPreview(player: monitor).aspectRatio(640.0 / 288, contentMode: .fit)
                        .accessibilityLabel("Traffic sample: download above upload, in megabits per second")
                    Button("Close Picture in Picture") { stopMonitor() }
                } else {
                    Button { startMonitor(for: origin) } label: { Label("Traffic in Picture in Picture", systemImage: "pip.enter") }
                }
                if let message = monitor.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                #endif
            } header: {
                Text("Display")
            } footer: {
                Text("Pocket Mode dims the screen and keeps this iPhone unlocked.")
            }
        }
    }

    @ViewBuilder
    private var warningsSection: some View {
        let warnings = [conditions.thermalWarning, conditions.batteryWarning].compactMap { $0 }
        if !warnings.isEmpty {
            Section("Device warnings") {
                ForEach(warnings, id: \.self) { warning in
                    Label { Text(warning) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                }
            }
        }
    }

    private var pairingSection: some View {
        Section {
            if gateway.pairingLocked {
                // The lockout comes from the controller, not an app-side countdown or retry.
                TimelineView(.explicit(Self.lockoutRedraws(remaining: gateway.pairingLockoutRemaining()))) { context in
                    let remaining = gateway.pairingLockoutRemaining(at: context.date)
                    if remaining > 0 {
                        Text("Too many failed attempts. You can pair again in \(Self.waitText(remaining)).")
                    } else {
                        pairingControls(at: Date())
                    }
                }
            } else {
                PairingPresentationClock(phase: gateway.pairingPhase) { date in
                    pairingControls(at: date)
                }
            }
            if let message = gateway.pairingMessage { Text(message).font(.footnote) }
            ForEach(gateway.pairedClients, id: \.self) { client in
                Group {
                    if client == gateway.activeClient {
                        LabeledContent(Self.label(client), value: gateway.controlConnected ? "Connected" : "Reconnecting")
                    } else {
                        Text(Self.label(client))
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Remove", role: .destructive) { pendingRemoval = client }
                }
            }
        } header: {
            Text(gateway.pairedClients.isEmpty ? "Pair your first Mac" : "Macs")
        } footer: {
            if !gateway.pairedClients.isEmpty {
                Text("Swipe a Mac to remove it. Removing disconnects it at once.")
            }
        }
    }

    @ViewBuilder
    private func pairingControls(at date: Date) -> some View {
        switch gateway.pairingPhase.prompt(bluetooth: gateway.bluetooth, at: date) {
        case .invite(let expired):
            if expired { Text("The invitation expired. Open a new one when your Mac is ready.") }
            else if gateway.pairedClients.isEmpty { Text("Pair first, then start the relay. Both devices will ask you to compare a code.") }
            Button(expired ? "Invite Mac again" : "Pair a Mac") { gateway.openPairingWindow() }
        case .unavailable(let reason, let offerSettings):
            Text(reason)
            if offerSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Topspot Settings", destination: settings)
            }
        case .progress(let message):
            Text(message)
        case .digits(let code, let alreadyConfirmed):
            Text(alreadyConfirmed ? "Confirmed on this iPhone. Finish on your Mac."
                                  : "Compare all six digits with the code on your Mac.")
            // At accessibility sizes a single row can overflow. Keep the same digit order
            // when shown on two lines, and announce the complete code only once.
            ViewThatFits(in: .horizontal) {
                Text(verbatim: code).fixedSize()
                Text(verbatim: String(code.prefix(3)) + "\n" + String(code.dropFirst(3)))
            }
            .font(.system(.largeTitle, design: .monospaced))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Pairing code: " + code.map(String.init).joined(separator: " "))
            if !alreadyConfirmed {
                Button("Codes match") { answerDisplayedCode(code, matches: true) }
                Button("Codes don’t match", role: .destructive) { answerDisplayedCode(code, matches: false) }
            }
        }
    }

    private func answerDisplayedCode(_ code: String, matches: Bool) {
        guard gateway.bluetooth == .poweredOn, gateway.pairingPhase == .compare(code) else { return }
        gateway.answerPairingCode(matches: matches)
    }

    private var storageSection: some View {
        Section {
            Label("Secure storage unavailable", systemImage: "lock")
            Text("If your iPhone just restarted, unlock it before retrying.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Retry") { gateway.retryStorage() }
        }
    }

    // MARK: Wording

    private var pocketPresentation: Binding<PocketConsent.Request?> {
        let presented = pocket.ticket
        return Binding(get: { pocket.ticket }, set: { value in
            if value == nil, let presented { pocket.cancel(presented) }
        })
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    static func label(_ client: PeerID) -> String { "Mac " + String(client.raw.prefix(6)) }

    /// Plain time left, rounded up to the minute: "less than a minute", "9 minutes",
    /// "1 hour", "2 hours 5 minutes".
    static func waitText(_ seconds: TimeInterval) -> String {
        guard seconds >= 60 else { return "less than a minute" }
        let minutes = Int((seconds / 60).rounded(.up))
        func count(_ value: Int, _ unit: String) -> String { "\(value) \(unit)" + (value == 1 ? "" : "s") }
        guard minutes >= 60 else { return count(minutes, "minute") }
        let hours = count(minutes / 60, "hour")
        return minutes % 60 == 0 ? hours : hours + " " + count(minutes % 60, "minute")
    }

    /// When the lockout text changes: now, half a second after each whole minute left is
    /// reached, and just after the end, when the button returns. At most 1,442 dates (24 h).
    static func lockoutRedraws(remaining: TimeInterval, now: Date = Date()) -> [Date] {
        let end = now.addingTimeInterval(max(0, remaining))
        let minutes = Int((max(0, remaining) / 60).rounded(.up))
        return [now] + (0...minutes).reversed().map { end.addingTimeInterval(0.5 - Double($0) * 60) }.filter { $0 > now }
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        guard let rate = StatusPresentation.measuredBytesPerSecond(bytesPerSecond) else { return "Not measured" }
        return rate == 0 ? "0 B/s" : bytes(rate) + "/s"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// The invite and any competing relay hint must both refresh at expiry, even if
/// the running relay has no state to publish. No periodic redraw is needed.
private struct PairingPresentationClock<Content: View>: View {
    let phase: GatewayPairingPhase
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        let now = Date()
        if case .discoverable(let deadline) = phase, now < deadline {
            TimelineView(.explicit([now, deadline])) { context in
                content(max(context.date, Date()))
            }
        } else {
            content(now)
        }
    }
}

private struct RelayHeadline: View {
    @ObservedObject var gateway: GatewayController
    private func nextStep(at date: Date) -> String? {
        GatewayReadout.nextStep(for: gateway.relayPresentationStatus, bluetooth: gateway.bluetooth,
                                cellular: gateway.cellularAvailable, hasPairedMac: !gateway.pairedClients.isEmpty,
                                awaitingTraffic: gateway.awaitingTrafficAfterReturn,
                                pairing: gateway.pairingPhase, at: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(gateway.readout.title)
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            PairingPresentationClock(phase: gateway.pairingPhase) { date in
                if let hint = nextStep(at: date) {
                    Text(hint).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Observe the controller inside the destination: connection changes and expiration
/// of a deep link must update even while the user stays on the details screen.
private struct GatewayDetails: View {
    @ObservedObject var gateway: GatewayController
    let sessionID: UUID?

    var body: some View {
        List {
            if let sessionID, !gateway.running || !GatewayRefreshRegistry.shared.matches(sessionID) {
                Label("This session is no longer current.", systemImage: "clock")
            } else {
                Section("This iPhone") {
                    RelayHeadline(gateway: gateway)
                    LabeledContent("Mac", value: gateway.activeClient.map(GatewayView.label) ?? "None")
                    LabeledContent("Data link", value: dataLinkText)
                    LabeledContent("Bluetooth control", value: bluetoothText)
                    LabeledContent("Cellular", value: gateway.cellularAvailable ? "Available" : "Unavailable")
                }
                if gateway.running {
                    Section("Traffic since relay start") {
                        TrafficRows(traffic: gateway.traffic, relayReady: gateway.readout.health == .serving)
                    }
                }
            }
        }
    }

    private var dataLinkText: String {
        guard gateway.liveConnectionID != nil else { return "None" }
        return gateway.activeTransport.map(GatewayActivity.title) ?? "None"
    }

    private var bluetoothText: String {
        switch gateway.bluetooth {
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Allow Bluetooth in Settings"
        case .unsupported: return "Not available"
        case .unknown: return "Starting"
        case .poweredOn:
            if gateway.controlConnected { return "Connected, encrypted" }
            if case .controlRecovering = gateway.status { return "Mac out of reach" }
            return gateway.running ? "Waiting for your Mac" : "Ready"
        }
    }
}

private extension GatewayController {
    var pocketConnection: UUID? { running ? liveConnectionID : nil }
}

private struct PocketPresentationView: View {
    let request: PocketConsent.Request
    @Binding var pocket: PocketConsent
    @ObservedObject var gateway: GatewayController
    @Environment(\.scenePhase) private var scenePhase

    private var permitsDisplay: Bool {
        pocket.permitsDisplay(request, live: gateway.pocketConnection, foreground: scenePhase == .active)
    }

    var body: some View {
        if permitsDisplay {
            PocketModeView(isCurrent: { permitsDisplay }, onExit: { pocket.cancel(request) })
        } else if pocket.isCurrent(request, live: gateway.pocketConnection, foreground: scenePhase == .active) {
            PocketModeWarning(
                onContinue: { pocket.confirm(request, live: gateway.pocketConnection, foreground: scenePhase == .active) },
                onCancel: { pocket.cancel(request) })
        }
    }
}

/// The traffic rows (P2.5): the only view that observes the per-sample figures, so a sample
/// redraws the rate and total rows without refreshing the entire screen.
struct TrafficRows: View {
    @ObservedObject var traffic: LiveValue<GatewayTraffic>
    let relayReady: Bool

    var body: some View {
        if relayReady, let rates = traffic.value.rates {
            LabeledContent("Download rate", value: GatewayView.rate(rates.down))
            LabeledContent("Upload rate", value: GatewayView.rate(rates.up))
        }
        LabeledContent("Downloaded", value: GatewayView.bytes(traffic.value.downloaded))
        LabeledContent("Uploaded", value: GatewayView.bytes(traffic.value.uploaded))
    }
}

/// First-run explanation, shown once and again from "How Topspot works".
struct IntroView: View {
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Topspot lets your paired Mac use this iPhone's cellular data.")
                        .font(.title3.bold())
                    point("antenna.radiowaves.left.and.right",
                          "Your Mac finds and controls this iPhone over Bluetooth. Only a Mac you paired, by confirming the same code on both devices, is accepted, and every connection is encrypted.")
                    point("wifi",
                          "Data goes over a direct peer-to-peer Wi-Fi link between the two devices, or over Bluetooth when traffic is light. A USB cable is used only if you choose it on your Mac.")
                    point("personalhotspot",
                          "Personal Hotspot stays off. Topspot never turns it on, joins it or uses it, and you don't need to enable it.")
                    point("cellularbars",
                          "Traffic leaves this iPhone only over cellular, never over Wi-Fi.")
                    point("lock",
                          "Whether sharing continues while this iPhone is locked is still being measured. If your Mac loses the connection, open Topspot.")
                }
                .padding()
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Continue", action: onDone) }
            }
        }
        .interactiveDismissDisabled()
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
    }
}

/// A user-initiated export of the gateway trace (T1).
struct DiagnosticsView: View {
    @ObservedObject var gateway: GatewayController

    var body: some View {
        let text = gateway.diagnosticsText()
        List {
            #if TOPSPOT_TRAFFIC_PIP
            if let run = gateway.lastBackgroundTraffic {
                Section("Last time in background") {
                    LabeledContent("Time away", value: "\(run.duration) s")
                    LabeledContent("Longest sampling gap", value: "\(run.longestGap) s")
                    LabeledContent("Samples with traffic", value: "\(run.progress) of \(run.readings)")
                    LabeledContent("With PiP playing", value: "\(run.videoProgress)")
                    LabeledContent("With data protected", value: "\(run.protectedProgress)")
                    Text("Counts show relay bytes moving between samples up to five seconds apart. PiP and protected counts exclude transfer grace time. A gap alone doesn’t prove suspension. Not included in shared diagnostics.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            #endif
            Section {
                Text("This timeline records when the app, relay, Bluetooth, or cellular connection changed.")
                Text("It stays on this iPhone unless you share it. It excludes websites, addresses, device names and IDs, keys, and traffic contents.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Events", value: "\(gateway.diagnosticsEntryCount)")
                if gateway.diagnosticsDropped > 0 {
                    LabeledContent("Older events dropped", value: "\(gateway.diagnosticsDropped)")
                }
                ShareLink(item: text, subject: Text("Topspot diagnostics")) {
                    Label("Share diagnostics", systemImage: "square.and.arrow.up")
                }
                .disabled(text.isEmpty)
            }
        }
        .navigationTitle("Diagnostics")
    }
}
