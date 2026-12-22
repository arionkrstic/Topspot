import SwiftUI
import TopspotCore

/// The gateway screen (D06): Start/Stop, who is connected and over which link, Bluetooth
/// control, cellular, traffic, battery and heat, paired Macs and removal, Pocket Mode and
/// a diagnostics export the user chooses to share. Small and native on purpose.
///
/// Status: not yet compiled on an Apple SDK.
struct GatewayView: View {
    @ObservedObject var gateway: GatewayController
    @StateObject private var conditions = DeviceConditions()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("topspot.introSeen") private var introSeen = false
    @State private var showIntro = false
    @State private var showPocketWarning = false
    @State private var pocketRequested = false
    @State private var pocketMode = false
    #if TOPSPOT_TRAFFIC_PIP
    @StateObject private var monitor = TrafficPiP()
    private func cancelPocketHandoff() {
        _ = monitor.consumeRestore(active: false, running: false)
    }
    private func restorePocket() {
        if monitor.consumeRestore(active: scenePhase == .active, running: gateway.running) {
            showPocketWarning = true
        }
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
                    statusSection
                    warningsSection
                    if gateway.running { trafficSection }
                    pairingSection
                    pairedSection
                }
                Section {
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
            } message: { _ in
                Text("It is disconnected now and must pair again before it can use this iPhone.")
            }
        }
        #if TOPSPOT_TRAFFIC_PIP
        .onChange(of: monitor.open) { _, open in if !open { restorePocket() } }
        .onChange(of: monitor.restore) { _, restore in if restore { restorePocket() } }
        .onChange(of: scenePhase) { _, phase in if phase == .active { restorePocket() } }
        .onChange(of: gateway.running) { _, running in
            if !running { monitor.stop(); restorePocket(); pocketMode = false; showPocketWarning = false }
        }
        .onChange(of: gateway.activeTransport) { _, link in if link == nil { monitor.stop(); cancelPocketHandoff() } }
        .onChange(of: gateway.activeClient) { _, _ in monitor.stop(); cancelPocketHandoff() }
        #endif
        .onOpenURL { url in
            guard let id = GatewaySessionLink.id(url) else { return }
            requestedSession = SessionRequest(id: id)
        }
        .sheet(item: $requestedSession) { request in
            NavigationStack {
                List {
                    if gateway.running && GatewayRefreshRegistry.shared.matches(request.id) {
                        Section("This iPhone") {
                            LabeledContent("Gateway", value: gateway.readout.title)
                            LabeledContent("Bluetooth control", value: bluetoothText)
                            LabeledContent("Data link", value: gateway.activeTransport.map(GatewayActivity.title) ?? "None")
                            LabeledContent("Cellular", value: gateway.cellularAvailable ? "Available" : "Unavailable")
                            returnNotice
                            Text("This iPhone does not verify Mac system routing or end-to-end Internet access.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        Label("This session is no longer current.", systemImage: "clock")
                    }
                }
                .navigationTitle("Session details")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { requestedSession = nil } } }
            }
        }
        .sheet(isPresented: $showPocketWarning, onDismiss: {
            // Wait until the warning has actually dismissed before presenting the cover.
            pocketMode = pocketRequested && gateway.running && scenePhase == .active
            pocketRequested = false
        }) {
            PocketModeWarning(onContinue: { pocketRequested = true; showPocketWarning = false },
                              onCancel: { showPocketWarning = false })
        }
        .fullScreenCover(isPresented: $pocketMode) {
            PocketModeView { pocketMode = false }
        }
        .onAppear {
            conditions.start()
            if !introSeen { showIntro = true }
        }
        // P2.5: battery and heat readings only redraw this screen while it can be seen.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { pocketRequested = false }
            if phase == .active { conditions.start() } else if phase == .background { conditions.stop() }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var returnNotice: some View {
        if gateway.awaitingTrafficAfterReturn {
            Text("No traffic seen since returning. If sharing has stalled, reconnect on the Mac.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var statusSection: some View {
        Section {
            LabeledContent("Status", value: gateway.readout.title)
            LabeledContent("Mac", value: gateway.activeClient.map(Self.label) ?? "None")
            LabeledContent("Data link", value: gateway.activeTransport.map(GatewayActivity.title) ?? "None")
            LabeledContent("Bluetooth control", value: bluetoothText)
            LabeledContent("Cellular", value: gateway.cellularAvailable ? "Available" : "Unavailable")
            if gateway.running && gateway.readout.health == .serving {
                LabeledContent("Internet access", value: "Not verified by this iPhone")
            }
            if gateway.running {
                returnNotice
                #if TOPSPOT_TRAFFIC_PIP
                if monitor.open {
                    TrafficPreview(player: monitor).aspectRatio(640.0 / 288, contentMode: .fit)
                        .accessibilityLabel("Live traffic, download above upload, in megabits per second")
                    Button("Close PiP") { monitor.stop() }
                } else if gateway.activeTransport != nil {
                    Button { monitor.start(gateway) } label: { Label("Traffic PiP", systemImage: "pip.enter") }
                    Text("Expand for Pocket Mode. Locking may pause sharing.").font(.caption).foregroundStyle(.secondary)
                }
                if let message = monitor.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                #endif
                Button("Pocket Mode…") {
                    #if TOPSPOT_TRAFFIC_PIP
                    monitor.stop()
                    #endif
                    showPocketWarning = true
                }
                Button("Stop gateway…", role: .destructive) { confirmStop = true }
                    .confirmationDialog("Disconnect every Mac and end this session?", isPresented: $confirmStop, titleVisibility: .visible) {
                        Button("Stop gateway", role: .destructive) { gateway.stop() }
                        Button("Cancel", role: .cancel) {}
                    }
            } else {
                Button("Start") { gateway.start() }
            }
        } footer: {
            if gateway.running {
                Text("Switching apps or locking may pause sharing. Keep Topspot open or use Pocket Mode to stay awake and unlocked.")
            }
        }
    }

    @ViewBuilder
    private var warningsSection: some View {
        let warnings = [
            conditions.thermalWarning,
            conditions.batteryWarning,
            gateway.running && !gateway.cellularAvailable ? "No cellular data. Internet sharing requires a cellular connection." : nil,
        ].compactMap { $0 }
        if !warnings.isEmpty {
            Section {
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var trafficSection: some View {
        Section("Traffic") { TrafficRows(traffic: gateway.traffic) }
    }

    private var pairingSection: some View {
        Section("Pairing") {
            if let code = gateway.pairingCode {
                Text(code).font(.system(.largeTitle, design: .monospaced))
                Button("Codes match") { gateway.answerPairingCode(matches: true) }
                Button("Don't match", role: .destructive) { gateway.answerPairingCode(matches: false) }
            } else if gateway.pairingLocked {
                // Counts down in wall-clock time, as the lockout itself is measured. P2.5: the
                // text shows whole minutes, so it redraws only when that changes, not every second.
                TimelineView(.explicit(Self.lockoutRedraws(remaining: gateway.pairingLockoutRemaining()))) { context in
                    let remaining = gateway.pairingLockoutRemaining(at: context.date)
                    if remaining > 0 {
                        Text("Too many failed attempts. You can pair again in \(Self.waitText(remaining)).")
                    } else {
                        Button("Pair a Mac") { gateway.openPairingWindow() }
                    }
                }
            } else {
                Button("Pair a Mac") { gateway.openPairingWindow() }
            }
            if let message = gateway.pairingMessage { Text(message).font(.footnote) }
        }
    }

    private var pairedSection: some View {
        Section {
            if gateway.pairedClients.isEmpty {
                Text("No Macs yet").foregroundStyle(.secondary)
            }
            ForEach(gateway.pairedClients, id: \.self) { client in
                HStack {
                    Text(Self.label(client))
                    Spacer()
                    if client == gateway.activeClient {
                        Text(gateway.controlConnected ? "Connected" : "Reconnecting")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { pendingRemoval = client }
                }
            }
        } header: {
            Text("Paired Macs")
        } footer: {
            if !gateway.pairedClients.isEmpty {
                Text("Swipe a Mac to remove it. Removing disconnects it at once.")
            }
        }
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

    private var removalPresented: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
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

/// The traffic rows (P2.5): the only view that observes the per-sample figures, so a sample
/// redraws these three rows and nothing else.
struct TrafficRows: View {
    @ObservedObject var traffic: LiveValue<GatewayTraffic>

    var body: some View {
        LabeledContent("Download", value: GatewayView.rate(traffic.value.downloadRate))
        LabeledContent("Upload", value: GatewayView.rate(traffic.value.uploadRate))
        LabeledContent("Since gateway start", value: "↓ " + GatewayView.bytes(traffic.value.downloaded)
                       + "  ↑ " + GatewayView.bytes(traffic.value.uploaded))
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
                Text("A timeline of this iPhone's connection events: status changes, which link was used, when links started, failed or resumed, Bluetooth and cellular changes, and app lifecycle, each with a time in seconds.")
                Text("It contains no websites or addresses, no device names or identifiers, no keys and no traffic contents. It stays on this iPhone unless you share it.")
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