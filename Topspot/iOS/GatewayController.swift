import Combine
import Foundation
import Network
import PassthroughCore
import TopspotBluetooth
import TopspotCore
import TopspotNetwork
import TopspotSecurity

/// The iPhone gateway: advertises over Bluetooth, authenticates paired Macs, answers
/// mode proposals and accepts only the data path it armed. Runs on the main queue.
///
/// Each bound data link carries the inherited `Mux`; every stream the Mac opens goes to
/// the inherited `SOCKS5Server`, configured with no listener of its own and strict
/// cellular egress, so the only way in is an authenticated Topspot link and traffic
/// never leaves over Wi-Fi.
///
/// Authorization (S1.2). Nothing reaches the gateway machine, the data links, the mux or
/// SOCKS unless it came from the peer the machine accepted as its client:
/// - A Bluetooth subscriber gets a Noise responder only while the gateway runs; while
///   stopped it may only pair, and only inside an open pairing window.
/// - The responder is built from keys that are both stored and still paired in the
///   machine, so a key revoked during this run is not accepted.
/// - After the handshake, a peer the machine did not take as its client (not running,
///   revoked, or a second Mac while another one's session is held) is dropped.
/// - Decrypted control is passed on only while its sender is the machine's client.
/// - Data links finish a Noise KK handshake bound to the control session hash, the
///   client's stored key and the armed transport before any byte reaches the mux, and
///   the machine binds only the transport it armed.
/// - A mux belongs to the client that started it; it ends as soon as the machine's
///   client changes, so a later client can never resume another client's streams.
///
/// Failure handling. A Bluetooth flow violation, an unexpected control message or a
/// failed decryption ends the client's whole session at once: every data link closes,
/// the mux ends and the Bluetooth service is reset so the Mac must reconnect and
/// authenticate again. A radio loss (unsubscribe) keeps the machine's bounded
/// control-loss grace instead. A data link that fails is closed and reported, and the
/// mux waits for a resume on the next agreed link (D11).
///
/// Diagnostics (T1). A `TraceRecorder` keeps typed, redacted gateway events in memory;
/// it is exported only when the user shares it.
///
/// Status: not yet compiled on an Apple SDK.
final class GatewayController: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status: GatewaySessionStatus = .stopped
    @Published private(set) var cellularAvailable = false
    @Published private(set) var bluetooth: BluetoothAvailability = .unknown
    /// True while an authenticated, encrypted control session with the client is up.
    @Published private(set) var controlConnected = false
    @Published private(set) var activeClient: PeerID?
    @Published private(set) var activeTransport: TransportKind?
    @Published private(set) var traffic = GatewayTraffic()
    @Published private(set) var pairedClients: [PeerID] = []
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingMessage: String?
    /// True while failed attempts have paused pairing. The screen reads the time left from
    /// `pairingLockoutRemaining(at:)`; this only says to show it.
    @Published private(set) var pairingLocked = false

    private let store: DeviceStore
    private let identity: DeviceIdentity
    private let peripheral = ControlPeripheral(queue: .main, restoreIdentifier: "topspot.gateway")
    private let dialer = PeerWiFiDialer(queue: .main)
    private let usbListener = USBDataListener(queue: .main)
    private let cellularMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private var gateway: GatewayMachine
    private var secure: SecureControlResponder?
    private var dataLinks: [TransportKind: SecureConnection] = [:]
    private var bleData: SecureStreamSession?
    private var streams: [TransportKind: RecordByteStream] = [:]
    private var mux: Mux?
    private var muxTransport: TransportKind?
    /// The client whose session the mux carries. The mux never outlives it.
    private var muxOwner: PeerID?
    private var awaitingResume: TransportKind?
    private let muxQueue = DispatchQueue(label: "topspot.gateway.mux")
    private lazy var socks: SOCKS5Server = {
        var configuration = SOCKS5Server.Configuration()
        configuration.listens = false
        configuration.loopbackOnly = true
        configuration.strictCellular = true
        configuration.refuseLocalDestinations = true
        // D05: no destination or DNS server in any log; never a public resolver
        // for the Mac's local DNS (docs/SOCKS-PRIVACY.md).
        configuration.logsDestinations = false
        configuration.localDNSFallback = .deviceResolverOnly
        return SOCKS5Server(configuration: configuration, authenticator: nil)
    }()
    private var window = PairingWindow()
    private let activity = GatewayActivity()
    private var meter = TrafficMeter(windowSize: 2)
    private var sampler: Timer?
    /// T1.4: BLE flow counters are traced at most this often while they change
    /// (evidence/B2.2-ble-procedure.md recommends 2 s).
    private static let bleFlowTraceInterval: TimeInterval = 2
    private var bleFlowGate = BLEFlowTraceGate(interval: GatewayController.bleFlowTraceInterval)
    private var pairing: (responder: PairingResponder, confirmation: PairingConfirmation?)?
    /// Counts pairing exchanges, so a timeout scheduled for one never ends a later one.
    private var pairingAttempt = 0
    /// Counts BLE data arms, so a ready deadline scheduled for one never fails a later one.
    private var bluetoothArm = 0

    /// The subscribed Bluetooth central, if any. Pairing may use it while stopped.
    private var bluetoothCentral: UUID?
    /// Set when the current Bluetooth client broke protocol; everything it sends is
    /// ignored until the link is reset and a client subscribes again.
    private var quarantined = false
    /// True once the Mac on the current control link has sent a sealed message that opened.
    /// Answering handshake message 1 is not enough: KK lets anyone replay a recorded message 1,
    /// but only the Mac holding the key can seal the first transport message (docs/SECURITY.md gap 1).
    private var controlProven = false
    private var bluetoothResetPending = false

    private var trace = TraceRecorder(origin: ProcessInfo.processInfo.systemUptime)
    private var tracedStatus: SessionStatus?
    private var lifecycle: LifecycleTracer?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// The single pending machine wake (P2.2) and the current sampler period.
    private var pendingWake: DispatchWorkItem?
    private var samplerInterval: TimeInterval = 1
    /// Wall-clock seconds for the pairing window and its persisted ledger (gap 4): uptime
    /// restarts at boot, so a lockout measured in uptime would end early after a restart.
    private var wallClock: TimeInterval { Date().timeIntervalSince1970 }

    /// W2.3 recovery switches, from a debug-only setting (docs/RECOVERY.md). Release builds
    /// always run the control, which is today's behaviour.
    static let recovery: RecoverySettings = {
        #if DEBUG
        return RecoverySettings.fromDebugSetting(UserDefaults.standard.string(forKey: RecoverySettings.debugSettingKey))
        #else
        return .control
        #endif
    }()

    init(store: DeviceStore = KeychainDeviceStore(service: (Bundle.main.bundleIdentifier ?? "topspot") + ".keys")) {
        self.store = store
        identity = (try? store.identity()) ?? DeviceIdentity()
        // Failures and lockouts persist across launches; a missing or corrupt record starts
        // a short lockout, and saving it straight away replaces a corrupt one.
        window = PairingWindow(ledger: store.pairingLedger(now: Date().timeIntervalSince1970))
        try? store.save(window.ledger)
        let peers = (try? store.pairedPeers()) ?? []
        // Every stored property must be set before a @Published setter (which reads self) runs.
        gateway = GatewayMachine(pairedClients: peers, localTransports: [.bluetooth, .peerWiFi, .usb])
        pairedClients = Array(peers).sorted { $0.raw < $1.raw }
        refreshPairingLock()
        record(.lifecycle("launch"))
        record(.recovery(Self.recovery))
        recordStatusIfChanged()
        // A fresh process is never serving, so a Live Activity left by an earlier run is stale.
        activity.endAll()
        wirePeripheral()
        cellularMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                let available = path.status == .satisfied
                if available != self.cellularAvailable { self.record(.cellular(available)) }
                self.cellularAvailable = available
                self.apply(self.gateway.handle(.cellularChanged(available), now: self.now))
            }
        }
        cellularMonitor.start(queue: .main)
    }

    // MARK: User actions

    func start() {
        guard !running else { return }
        // iOS exposes no public signal for a cable to a Mac; the Mac detects it through
        // usbmuxd and USB is used only when the user selects it there.
        apply(gateway.handle(.usbAttachment(true), now: now))
        socks.counter.reset()
        meter.reset()
        traffic = GatewayTraffic()
        try? socks.start()
        running = true
        record(.recovery(Self.recovery))
        apply(gateway.handle(.userStart, now: now))
        activity.start()
        startSampling()
        // A Mac that subscribed while stopped (for pairing) now gets a control session.
        if bluetoothCentral != nil, !quarantined { beginControlSession() }
    }

    /// Ends every client session and data path, the mux, the SOCKS server and the Live
    /// Activity, whatever state the session was in.
    func stop() {
        guard running else { return }
        apply(gateway.handle(.userStop, now: now))
        running = false
        for kind in TransportKind.allCases { close(kind) }
        secure = nil
        endMux()
        socks.stop()
        stopSampling()
        refreshPublished()
        activity.end()
    }

    @discardableResult
    private func saveLedger() -> Bool { (try? store.save(window.ledger)) != nil }

    func openPairingWindow() {
        let opened = window.open(now: wallClock)
        refreshPairingLock()
        guard opened else {
            // The pairing screen shows the time left while `pairingLocked` is set.
            pairingMessage = nil
            return
        }
        guard saveLedger() else {
            window.close()
            pairingMessage = "Pairing is unavailable: this iPhone could not save its pairing record."
            return
        }
        pairingMessage = "On your Mac, choose Pair an iPhone."
        peripheral.startAdvertising()
    }

    /// Seconds until pairing is possible again, in wall-clock time like the window and its
    /// saved record (gap 4); 0 when pairing is not paused.
    func pairingLockoutRemaining(at date: Date = Date()) -> TimeInterval {
        window.remainingLockout(now: date.timeIntervalSince1970)
    }

    private func refreshPairingLock() {
        let locked = window.isLocked(now: wallClock)
        if locked != pairingLocked { pairingLocked = locked }
    }

    func answerPairingCode(matches: Bool) {
        guard var current = pairing, var confirmation = current.confirmation else { return }
        let actions = confirmation.userAnswered(codesMatch: matches, now: now)
        current.confirmation = confirmation
        pairing = current
        perform(actions)
    }

    /// Removes a Mac: its stored key, any live or held session, its data links and its mux.
    func revoke(_ client: PeerID) {
        record(.lifecycle("pairingRevoked"))  // T1.4: live access ends even if the Keychain refuses
        let keyRemoved = (try? store.revoke(client)) != nil
        // Live access ends even if the Keychain refused, and the machine no longer
        // accepts this Mac for the rest of this run.
        // Replacing the responder's keys ends a live session with this Mac at once (gap 7).
        let allowed = ((try? store.pairedKeys()) ?? []).filter {
            let peer = DeviceIdentity.peerID(for: $0)
            return peer != client && gateway.pairedClients.contains(peer)
        }
        let wasControlPeer = secure?.replaceAllowedKeys(allowed) == .ended(client)
        let wasCurrentClient = gateway.client == client
        apply(gateway.handle(.clientRevoked(client), now: now))
        if muxOwner == client { endMux() }
        if wasControlPeer { dropControl() }
        if wasCurrentClient {
            // The Live Activity described the removed Mac's session: end it. A running
            // gateway gets a fresh one showing it waiting (Remove is a foreground action).
            activity.end()
            if running { activity.start() }
        }
        if keyRemoved {
            pairedClients.removeAll { $0 == client }
        } else {
            pairingMessage = "This Mac was disconnected, but its saved key could not be removed. Try again."
        }
    }

    // MARK: Diagnostics

    /// JSON Lines for a diagnostics export the user chooses to share. Entries are typed
    /// events with transport names and timings only: no destinations, addresses, device
    /// names, identifiers, keys or payload bytes.
    func diagnosticsText() -> String { trace.exportJSONLines() }

    var diagnosticsEntryCount: Int { trace.all.count }
    var diagnosticsDropped: Int { trace.dropped }

    /// Wires `LifecycleTracer` into the trace. Call once from the main actor; repeated
    /// calls do nothing. Observation only: it never extends execution.
    @MainActor
    func startLifecycleTrace() {
        guard lifecycle == nil else { return }
        let tracer = LifecycleTracer { [weak self] event, time in self?.record(event, at: time) }
        lifecycle = tracer
        tracer.start()
    }

    // MARK: Bluetooth

    private func wirePeripheral() {
        peripheral.onAvailability = { [weak self] availability in
            guard let self else { return }
            if availability != self.bluetooth { self.record(.bluetooth(availability)) }
            self.bluetooth = availability
        }
        peripheral.onClientSubscribed = { [weak self] central in
            guard let self else { return }
            self.bluetoothCentral = central
            self.quarantined = false
            // While stopped, a subscriber may only pair (and only inside an open window).
            if self.running { self.beginControlSession() }
        }
        peripheral.onClientGone = { [weak self] _ in
            guard let self else { return }
            self.bluetoothCentral = nil
            self.quarantined = false
            self.secure = nil
            self.controlProven = false
            if self.pairing != nil { self.endPairing("The Mac disconnected.", failed: true) }
            // BLE data rides this same connection, so it ended with it. Close it and tell
            // the machine before the control loss, in the same order as endClientSession:
            // the grace then covers only a data link that is really still up (peer Wi-Fi
            // or USB), and BLE's stream, backlog and arm do not linger through it. With
            // BLE active and nothing else, the machine ends the session at once.
            if self.hasPath(.bluetooth) {
                self.close(.bluetooth)
                self.apply(self.gateway.handle(.dataLinkClosed(.bluetooth), now: self.now))
            }
            // A radio loss keeps the machine's bounded grace for live data.
            self.apply(self.gateway.handle(.controlLost, now: self.now))
        }
        peripheral.onMessage = { [weak self] channel, bytes in self?.received(bytes, on: channel) }
        peripheral.onDataSpace = { [weak self] in self?.drainBluetooth() }
        peripheral.onProtocolError = { [weak self] _ in
            // The flow is failed and cannot recover without a reset of both ends.
            self?.endClientSession()
        }
        // BLE credit grants travel sealed in the control session (B2.3). Not yet compiled.
        peripheral.sealCredit = { [weak self] grant in self?.sealCreditGrant(grant) }
    }

    /// Seals a BLE credit grant in the client's control session (B2.3), or nil before it is
    /// established or after a protocol failure. Runs inside the peripheral's write pump, so it
    /// touches only `secure`. Not yet compiled.
    private func sealCreditGrant(_ grant: Data) -> Data? {
        guard !quarantined, var link = secure, link.isEstablished, let sealed = try? link.seal(grant) else { return nil }
        secure = link
        return sealed
    }

    private func beginControlSession() {
        let paired = (try? store.pairedKeys()) ?? []
        let allowed = paired.filter { gateway.pairedClients.contains(DeviceIdentity.peerID(for: $0)) }
        secure = SecureControlResponder(identity: identity, pairedPublicKeys: allowed)
        controlProven = false
        apply(gateway.handle(.controlConnected, now: now))
    }

    private func received(_ bytes: Data, on channel: BLEChannel) {
        guard !quarantined else { return }
        if channel == .data { return receivedBluetoothData(bytes) }
        if PairingMessage.isPairing(bytes) { return receivedPairing(bytes) }
        guard var link = secure else { return }
        do {
            switch try link.receive(bytes) {
            case .reply(let reply):
                secure = link
                // A handshake answer that cannot be queued leaves a session the Mac can never use.
                guard queueControl(reply), link.peer != nil else { return endClientSession() }
                // Not yet authenticated: a replayed message 1 also gets this far. The Mac
                // sends its capabilities and settings sealed straight after the handshake,
                // and the first one that opens proves it holds the key.
            case .control(let plaintext):
                secure = link
                guard let peer = link.peer else { return endClientSession() }
                if !controlProven {
                    controlProven = true
                    apply(gateway.handle(.clientAuthenticated(peer), now: now))
                }
                // Not running, revoked, or another Mac while a session is held: the
                // machine did not take this peer, so it gets no control at all.
                guard peer == gateway.client else { return endClientSession() }
                // B2.3 (not yet compiled): sealed BLE credit grants go to the flow, and the Mac's
                // advert decides whether grants travel sealed or, for an older Mac, in plaintext.
                if BLECreditGrant.isGrant(plaintext) { return peripheral.receiveSealedCredit(plaintext) }
                let message = try ControlCodec.decode(plaintext)
                if case .capabilities(let advert) = message {
                    peripheral.negotiateCredit(sealed: advert.features.contains(.sealedCredit))
                    record(.creditMode(peripheral.creditMode))
                }
                if case .proposeMode(let proposal) = message {
                    record(.proposal(proposal.mode, proposal.transport))
                    // B2.4: a BLE proposal marks the Mac's data boundary (it cut its unsent BLE data
                    // before queuing it), so a partly received or unread message of the abandoned
                    // session is dropped before any later data fragment is read.
                    if proposal.transport == .bluetooth { peripheral.discardInboundData() }
                }
                apply(gateway.handle(.received(message), now: now))
            }
        } catch {
            // Unknown Mac, tampering, replay or malformed control: end the session.
            endClientSession()
        }
    }

    /// Ends the current client's session after a protocol failure: every data path is
    /// closed before the machine hears of the control loss, so it ends the session
    /// instead of holding it for the control-loss grace; then the mux ends and the
    /// Bluetooth link is reset. Never called for an ordinary radio loss.
    private func endClientSession() {
        guard !quarantined else { return }
        quarantined = true
        secure = nil
        if pairing != nil { endPairing("Pairing failed.", failed: true) }
        record(.status(.offline(.controlLost)))
        // The control failure is the cause; the links are not recorded as failed.
        for kind in TransportKind.allCases where hasPath(kind) {
            close(kind)
            apply(gateway.handle(.dataLinkClosed(kind), now: now))
        }
        apply(gateway.handle(.controlLost, now: now))
        endMux()
        // B2.4: the loss is reported above, so the peripheral must not report it again.
        peripheral.markClientLossReported()
        bluetoothCentral = nil
        resetBluetoothLink()
    }

    private func hasPath(_ kind: TransportKind) -> Bool {
        dataLinks[kind] != nil || streams[kind] != nil || gateway.armed == kind || gateway.active == kind
            || (kind == .bluetooth && bleData != nil)
    }

    /// The machine asked for the control link to end (goodbye, Stop, a revoked or
    /// replaced client, a missed authentication deadline): no more control from this central,
    /// and the link is reset. The machine already knows control is gone, so the peripheral is
    /// told not to report this client (B2.4), and the cleanup `onClientGone` did for it is done
    /// here: a pairing on this link ends, and BLE data, which rides the same connection, closes.
    private func dropControl() {
        secure = nil
        controlProven = false
        if pairing != nil { endPairing("The Mac disconnected.", failed: true) }
        if hasPath(.bluetooth) {
            close(.bluetooth)
            apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
        }
        bleData = nil
        peripheral.markClientLossReported()
        bluetoothCentral = nil
        resetBluetoothLink()
    }

    /// iOS gives a peripheral no public call to disconnect one central. Removing and
    /// re-adding the service ends the subscription, discards the failed flow state and
    /// makes the Mac reconnect and authenticate from the start. Deferred one turn so a
    /// queued goodbye or decision can go out, and so the peripheral is not changed
    /// inside its own delegate callback.
    private func resetBluetoothLink() {
        guard !bluetoothResetPending else { return }
        bluetoothResetPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.bluetoothResetPending = false
            self.peripheral.stop()
            if self.running || self.window.isOpen(now: self.wallClock) { self.peripheral.startAdvertising() }
        }
    }

    // MARK: Gateway effects

    /// Queues one control message on the BLE flow; false if the control queue is full or
    /// refused it.
    private func queueControl(_ bytes: Data) -> Bool {
        (try? peripheral.send(bytes, on: .control)) == true
    }

    private func apply(_ effects: [GatewayEffect]) {
        // Set when a control message could not be queued. Room is checked before sealing
        // (B2.4), so a full control queue spends no Noise nonce; but a queue that full means
        // the Mac is not reading, so the session still fails closed, as before. A throw from
        // `sendSealedControl` means a sealed message was not queued: a nonce was spent, so the
        // Mac could open no later message on this session (sealed credit grants and pongs
        // included). Either way nothing more is sealed or armed, and the session ends once
        // the other effects have run.
        var controlBroken = false
        for effect in effects {
            switch effect {
            case .startAdvertising:
                peripheral.startAdvertising()
            case .stopAdvertising:
                // Stop advertising now, but remove the service one turn later (as the reset
                // does) so a goodbye queued by the same Stop can still go out.
                peripheral.stopAdvertising()
                resetBluetoothLink()
            case .send(let message):
                guard !controlBroken, secure?.isEstablished == true,
                      let bytes = try? ControlCodec.encode(message) else { continue }
                guard peripheral.canQueueControl(byteCount: BLESealedControl.sealedLength(plaintextLength: bytes.count)) else {
                    controlBroken = true
                    continue
                }
                let queued: Bool
                do {
                    queued = try peripheral.sendSealedControl(plaintextLength: bytes.count) {
                        // A seal that fails spends no nonce here: nothing is stored, nothing sent.
                        guard var link = self.secure, let sealed = try? link.seal(bytes) else { return nil }
                        // Stored before returning: after queuing, the peripheral's pump may seal a
                        // credit grant on this session, and it must see the nonce this message used.
                        self.secure = link
                        return sealed
                    }
                } catch {
                    controlBroken = true
                    continue
                }
                guard queued else { continue }
                if case .modeDecision(let decision) = message { record(.decision(accepted: decision.accepted)) }
            case .armData(let kind):
                // endClientSession below closes the arm the machine already recorded.
                if controlBroken { continue }
                arm(kind)
            case .closeData(let kind):
                close(kind)
            case .disconnectControl:
                dropControl()
            case .wake(let time):
                // P2.2: the gateway's latest request is always its earliest deadline, so a new
                // wake replaces the pending one.
                pendingWake?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let missed = self.gateway.dataSetupTimeouts
                    let unauthenticated = self.gateway.authenticationTimeouts
                    let effects = self.gateway.handle(.tick, now: self.now)
                    if self.gateway.dataSetupTimeouts != missed, let kind = self.gateway.lastDataSetupTimeout {
                        self.record(.dataLinkFailed(kind))  // D1.5: armed but never bound
                    }
                    if self.gateway.authenticationTimeouts != unauthenticated {
                        self.record(.controlTimeout(.authentication))  // D1.6: connected, never authenticated
                    }
                    self.apply(effects)
                }
                pendingWake = item
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - now) + 0.001, execute: item)
            }
        }
        // A mux carries one client's streams; any change of client, or the end of the
        // session, ends it so no later peer can resume them.
        if muxOwner != nil, gateway.client != muxOwner { endMux() }
        refreshPublished()
        recordStatusIfChanged()
        activity.update(summary())
        if controlBroken { endClientSession() }
    }

    private func refreshPublished() {
        status = gateway.status
        activeClient = gateway.client
        activeTransport = gateway.active
        controlConnected = gateway.controlUp && gateway.client != nil && secure?.isEstablished == true
    }

    private func summary() -> GatewaySummary {
        let health: GatewaySummary.Health
        switch gateway.status {
        case .serving: health = cellularAvailable ? .serving : .offline
        case .controlRecovering: health = .reconnecting
        case .stopped: health = .offline
        default: health = .waiting
        }
        return GatewaySummary(clients: gateway.client == nil ? 0 : 1, transport: gateway.active, health: health,
                              bytesPerSecond: traffic.downloadRate + traffic.uploadRate,
                              sessionBytes: traffic.downloaded + traffic.uploaded)
    }

    // MARK: Traffic

    /// Samples the SOCKS server's byte counter once a second while running. A timer
    /// only fires while the process runs; it never keeps the app awake.
    private func startSampling() {
        stopSampling()
        bleFlowGate.reset()
        meter.record(socks.counter.snapshot())
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        sampler = timer
        samplerInterval = 1
    }

    private func stopSampling() {
        sampler?.invalidate()
        sampler = nil
    }

    private func sample() {
        let snapshot = socks.counter.snapshot()
        meter.record(snapshot)
        traffic = GatewayTraffic(downloadRate: meter.downRate, uploadRate: meter.upRate,
                                 downloaded: snapshot.rx, uploaded: snapshot.tx, openConnections: snapshot.active)
        activity.update(summary())
        sampleGatewayDemand(internetBytes: snapshot.rx)
        // T1.4: cumulative BLE flow counters, only when they changed (BLEFlowTraceGate).
        let flowSample = BLEFlowSample(peripheral.flowMetrics)
        if bleFlowGate.shouldRecord(flowSample, now: now) { record(.bleFlow(flowSample)) }
        // P2.2: read every 4 s while the gateway is idle or no report can go out. Tolerance stays
        // at or below 0.5 s so an idle reading stays inside the gateway's 5 s gap rule.
        let next = gateway.recommendedSampleInterval
        if next != samplerInterval, sampler != nil {
            sampler?.invalidate()
            let timer = Timer(timeInterval: next, repeats: true) { [weak self] _ in self?.sample() }
            timer.tolerance = next > 1 ? 0.5 : 0.25
            RunLoop.main.add(timer, forMode: .common)
            sampler = timer
            samplerInterval = next
        }
    }

    /// Reports what only the gateway sees (D18): cumulative bytes from the Internet and the
    /// queue toward the Mac on the active link. The machine sends a report only to the
    /// authenticated client that advertised the feature, at most once a second.
    private func sampleGatewayDemand(internetBytes: Int64) {
        guard running, gateway.client != nil else { return }
        var queued = 0
        var oldest: TimeInterval = 0
        if gateway.active == .bluetooth {
            let flow = peripheral.flowMetrics
            queued = flow.queuedDataBytes + bluetoothBacklog.reduce(0) { $0 + $1.count }
            oldest = flow.oldestQueuedAge
        }
        // Peer Wi-Fi and USB socket buffers are not visible here, so their queue reads as empty.
        let reading = GatewayDemandReading(time: now, bytesFromInternet: UInt64(max(0, internetBytes)),
                                           queuedBytes: queued, oldestQueuedAge: oldest)
        apply(gateway.handle(.demandSampled(reading), now: now))
    }

    // MARK: Data links

    private func arm(_ kind: TransportKind) {
        guard let control = secure, let sessionHash = control.sessionHash, let client = gateway.client,
              control.peer == client, let clientKey = try? store.publicKey(for: client) else {
            // Nothing can be bound without the client's session and stored key; release the arm.
            record(.dataLinkFailed(kind))
            return apply(gateway.handle(.dataLinkClosed(kind), now: now))
        }
        switch kind {
        case .peerWiFi:
            // The dialer tries every advertisement carrying the session tag until one completes
            // the bound handshake, so a copied advertisement cannot block peer Wi-Fi.
            dialer.onBound = { [weak self] link in self?.adopt(link, kind: .peerWiFi) }
            dialer.onAttemptFailed = { [weak self] _, observed in
                if let observed { self?.record(.pathObserved(observed, for: .peerWiFi)) }
            }
            dialer.onExhausted = { [weak self] _ in self?.linkFailed(.peerWiFi) }
            let identity = self.identity
            dialer.start(sessionHash: sessionHash) {
                try SecureStreamSession(responder: identity, clientKey: clientKey, sessionHash: sessionHash, armed: .peerWiFi)
            }
        case .usb:
            // Up to four loopback handshakes at once; the first whose key confirmation opens
            // binds (S1.4), so another app's stalled connection cannot hold the USB slot.
            usbListener.onBound = { [weak self] link in self?.adopt(link, kind: .usb) }
            usbListener.onAttemptFailed = { [weak self] _, observed in
                if let observed { self?.record(.pathObserved(observed, for: .usb)) }
            }
            // A listener that fails before any link bound leaves the arm with nothing to bind.
            usbListener.onFailure = { [weak self] _ in
                guard let self, self.dataLinks[.usb] == nil else { return }
                self.record(.lifecycle("listenerFailed"))
                self.linkFailed(.usb)
            }
            let identity = self.identity
            do {
                try usbListener.start {
                    try SecureStreamSession(responder: identity, clientKey: clientKey, sessionHash: sessionHash, armed: .usb)
                }
            } catch {
                record(.lifecycle("listenerFailed"))
                record(.dataLinkFailed(.usb))
                close(.usb)
                apply(gateway.handle(.dataLinkClosed(.usb), now: now))
            }
        case .bluetooth:
            // There is only one BLE data session: a new arm replaces any earlier one (a Mac
            // proposing BLE again while it is active). Close the old one first, so its stream
            // is detached (the mux suspends and resumes on the new session once it binds, D11)
            // and its sealed backlog never follows the new handshake. The machine still holds
            // BLE as active; the deadline below reports it closed if the new one never binds.
            if bleData != nil || streams[.bluetooth] != nil { close(.bluetooth) }
            // B2.4: this arm's decision marks the gateway's data boundary. Every unsent BLE data
            // byte is cut just before the decision is queued (the machine queues it after the
            // arm), and the Mac discards its inbound BLE data when it reads the acceptance.
            peripheral.cutPendingData()
            guard var session = try? SecureStreamSession(responder: identity, clientKey: clientKey,
                                                         sessionHash: sessionHash, armed: .bluetooth) else {
                record(.dataLinkFailed(.bluetooth))
                return apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
            }
            // Bounded like the other links (D20): not ready by the deadline, the arm fails.
            session.readyDeadline = now + Self.bluetoothReadyTimeout
            bleData = session
            bluetoothArm &+= 1
            let generation = bluetoothArm
            // Only the stream made here may use or close the BLE path: a mux still holding an
            // older, detached stream must not write into, or close, a newer BLE session.
            weak var made: RecordByteStream? = nil
            let stream = RecordByteStream(sendRecord: { [weak self] bytes in
                DispatchQueue.main.async {
                    guard let self, let made, self.streams[.bluetooth] === made else { return }
                    self.sendBluetoothData(bytes)
                }
                return true
            }, closeLink: { [weak self] in
                DispatchQueue.main.async {
                    // Like a peer Wi-Fi or USB link closing under the mux: close and report it.
                    guard let self, let made, self.streams[.bluetooth] === made else { return }
                    self.linkFailed(.bluetooth)
                }
            })
            made = stream
            streams[.bluetooth] = stream
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothReadyTimeout) { [weak self] in
                guard let self, self.bluetoothArm == generation, let session = self.bleData, !session.isEstablished else { return }
                self.linkFailed(.bluetooth)
            }
        }
    }

    /// How long an armed BLE data path may take to become ready: the Mac's default BLE data
    /// setup deadline, so the gateway never gives up first. A hypothesis to calibrate.
    private static let bluetoothReadyTimeout: TimeInterval = 15

    /// A peer Wi-Fi or USB link its dialer or listener already bound: the session-bound
    /// handshake completed and the Mac's key confirmation opened (W1.2, S1.4), so it is ready now.
    private func adopt(_ link: SecureConnection, kind: TransportKind) {
        guard dataLinks[kind] == nil else { return link.cancel() }
        wire(link, kind: kind)
        if let path = link.acceptedPath { record(.pathAccepted(path, for: kind)) }  // T1.4
        record(.dataLinkReady(kind))
        apply(gateway.handle(.dataLinkBound(kind), now: now))
        if gateway.active == kind { startMux(on: kind) }
    }

    private func wire(_ link: SecureConnection, kind: TransportKind) {
        dataLinks[kind] = link
        streams[kind] = RecordByteStream(sendRecord: { [weak link] bytes in
            DispatchQueue.main.async { link?.send(bytes) }
            return link != nil
        }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
        link.onEvent = { [weak self, weak link] event in
            guard let self else { return }
            switch event {
            case .ready:
                guard let link, self.dataLinks[kind] === link else { return }
                if let path = link.acceptedPath { self.record(.pathAccepted(path, for: kind)) }  // T1.4
                self.record(.dataLinkReady(kind))
                self.apply(self.gateway.handle(.dataLinkBound(kind), now: self.now))
                if self.gateway.active == kind { self.startMux(on: kind) }
            case .pathRejected(let observed):
                // Wrong interface (for example infrastructure Wi-Fi instead of AWDL).
                guard let link, self.dataLinks[kind] === link else { return }
                self.record(.pathObserved(observed, for: kind))
                self.linkFailed(kind)
            case .closed:
                // Our own `close` removes the link first, so only an unexpected end counts.
                if let link, self.dataLinks[kind] === link { self.linkFailed(kind) }
            case .data(let bytes):
                if self.awaitingResume == kind { self.resume(kind, with: bytes) } else { self.streams[kind]?.deliver(bytes) }
            }
        }
    }

    /// A data link failed or broke protocol: close it, tell the machine, and leave the
    /// mux suspended for a resume on the next agreed link.
    private func linkFailed(_ kind: TransportKind) {
        record(.dataLinkFailed(kind))
        close(kind)
        apply(gateway.handle(.dataLinkClosed(kind), now: now))
    }

    /// Starts the mux on a newly bound link, or continues the existing one: detach the
    /// old link, send this side's positions first, then resume when the Mac answers.
    private func startMux(on kind: TransportKind) {
        guard let stream = streams[kind], let sessionHash = secure?.sessionHash, let client = gateway.client else { return }
        if let mux, !mux.isClosed, muxOwner == client {
            if let old = muxTransport, old != kind { detach(old) }
            awaitingResume = kind
            mux.streamStates { [weak self] states in
                guard let record = try? ResumeRecord.encode(states.map(StreamPosition.init)) else { return }
                DispatchQueue.main.async { self?.sendRecord(record, on: kind) }
            }
            return
        }
        endMux()
        let newMux = Mux(transport: stream, isOpener: false, queue: muxQueue,
                         sessionID: MuxSession.id(for: sessionHash), resumable: true)
        newMux.onOpen = { [weak self] port, muxStream in
            // The Mac may only reach the SOCKS port; anything else is refused.
            guard port == LocalProxySOCKS.port, let self else { muxStream.cancel(); return }
            self.socks.accept(muxStream)
        }
        newMux.onClose = { [weak self, weak newMux] _ in
            DispatchQueue.main.async {
                guard let self, self.mux === newMux else { return }
                self.mux = nil
                self.muxTransport = nil
                self.muxOwner = nil
            }
        }
        newMux.start()
        mux = newMux
        muxTransport = kind
        muxOwner = client
    }

    private func resume(_ kind: TransportKind, with record: Data) {
        awaitingResume = nil
        guard let mux, muxOwner == gateway.client, let stream = streams[kind],
              let positions = try? ResumeRecord.decode(record) else {
            // An impossible or malformed resume is a data-link protocol failure.
            endMux()
            return linkFailed(kind)
        }
        mux.resume(on: stream, peerStreams: positions.map(\.muxState))
        muxTransport = kind
        self.record(.resume(streams: positions.count))
    }

    private func endMux() {
        mux?.close()
        mux = nil
        muxTransport = nil
        muxOwner = nil
        awaitingResume = nil
    }

    private func sendRecord(_ record: Data, on kind: TransportKind) {
        if kind == .bluetooth { sendBluetoothData(record) } else { dataLinks[kind]?.send(record) }
    }

    /// Detaching a link suspends the resumable mux; it ends by its own timeout, a change
    /// of client, a protocol failure or Stop.
    private func detach(_ kind: TransportKind) {
        streams.removeValue(forKey: kind)?.terminate(DataLinkClosed())
        if muxTransport == kind { muxTransport = nil }
        if awaitingResume == kind { awaitingResume = nil }
    }

    private func close(_ kind: TransportKind) {
        detach(kind)
        switch kind {
        case .peerWiFi:
            dialer.stop()
            dialer.onBound = nil
            dialer.onAttemptFailed = nil
            dialer.onExhausted = nil
        case .usb:
            usbListener.stop()
            usbListener.onBound = nil
            usbListener.onAttemptFailed = nil
            usbListener.onFailure = nil
        case .bluetooth:
            bleData = nil
            bluetoothBacklog.removeAll()
            // B2.4: no boundary is agreed here, so only data not yet released to the radio is
            // dropped; a message already being sent finishes, and the Mac drops it.
            peripheral.cancelPendingData()
        }
        dataLinks.removeValue(forKey: kind)?.close()
    }

    private func receivedBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            let wasEstablished = session.isEstablished
            let records = try session.receive(bytes, now: now)
            let output = session.takeOutput()
            bleData = session
            queueBluetooth(output)
            if !wasEstablished && session.isEstablished {
                record(.dataLinkReady(.bluetooth))
                apply(gateway.handle(.dataLinkBound(.bluetooth), now: now))
                if gateway.active == .bluetooth { startMux(on: .bluetooth) }
            }
            for record in records {
                guard bleData != nil else { return }
                if awaitingResume == .bluetooth { resume(.bluetooth, with: record) } else { streams[.bluetooth]?.deliver(record) }
            }
        } catch {
            // Failed handshake, tampering or replay on the BLE data path.
            linkFailed(.bluetooth)
        }
    }

    private func sendBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            try session.send(bytes)
            bleData = session
            queueBluetooth(session.takeOutput())
        } catch {
            linkFailed(.bluetooth)
        }
    }

    // MARK: BLE data backpressure

    /// Sealed bytes waiting for room in the BLE flow controller. Dropping them would
    /// corrupt the encrypted stream, so they wait, bounded, and the path fails if the
    /// bound is reached.
    private var bluetoothBacklog: [Data] = []
    private static let bluetoothBacklogLimit = 1 << 20

    private func queueBluetooth(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        bluetoothBacklog.append(bytes)
        if bluetoothBacklog.reduce(0, { $0 + $1.count }) > Self.bluetoothBacklogLimit {
            bluetoothBacklog.removeAll()
            return linkFailed(.bluetooth)
        }
        drainBluetooth()
    }

    private func drainBluetooth() {
        while let next = bluetoothBacklog.first {
            guard (try? peripheral.send(next, on: .data)) == true else { return }
            bluetoothBacklog.removeFirst()
        }
    }

    // MARK: Trace

    private func record(_ event: TraceEvent, at time: TimeInterval? = nil) {
        trace.record(event, now: time ?? now)
    }

    /// The gateway writes its state in the client's `SessionStatus` vocabulary, the only
    /// status `TraceEvent` holds, so `TraceAnalysis` can read both traces the same way:
    /// waiting → connectingControl, verifying → authenticating, connected without data →
    /// controlConnected or establishingData(armed), serving → online(link) or
    /// offline(noCellular), holding a session without control → controlRecovering(data
    /// still flowing, attempt 0; the Mac makes the attempts).
    static func traceStatus(of machine: GatewayMachine, cellular: Bool) -> SessionStatus {
        switch machine.status {
        case .stopped: return .stopped
        case .waitingForClient: return .connectingControl
        case .authenticating: return .authenticating
        case .clientConnected: return machine.armed.map { .establishingData($0) } ?? .controlConnected
        case .serving(_, let kind): return cellular ? .online(kind) : .offline(.noCellular)
        case .controlRecovering: return .controlRecovering(dataStillFlowing: machine.active, attempt: 0)
        }
    }

    private func recordStatusIfChanged() {
        let current = Self.traceStatus(of: gateway, cellular: cellularAvailable)
        guard current != tracedStatus else { return }
        tracedStatus = current
        trace.record(status: current, now: now)
    }

    // MARK: Pairing

    private func receivedPairing(_ bytes: Data) {
        guard let message = try? PairingMessage(decoding: bytes) else { return }
        switch message {
        case .commit(let commitment):
            guard pairing == nil, window.beginAttempt(now: wallClock) else {
                _ = try? peripheral.send(PairingMessage.abort.encoded(), on: .control)
                return
            }
            saveLedger()
            var responder = PairingResponder(localStatic: identity.privateKey)
            guard let offer = try? responder.respond(toCommitment: commitment) else { return endPairing("Pairing failed.", failed: true) }
            pairing = (responder, nil)
            // D1.6: the exchange holds this link, so its authentication deadline is suspended
            // until the pairing ends; without this the gateway drops the link after 10 s.
            apply(gateway.handle(.pairingInProgress(true), now: now))
            pairingAttempt &+= 1
            schedulePairingTimeout()
            _ = try? peripheral.send(PairingMessage.offer(offer).encoded(), on: .control)
        case .reveal(let reveal):
            guard var current = pairing, current.confirmation == nil else { return }
            guard let outcome = try? current.responder.finish(reveal: reveal) else {
                return endPairing("Pairing failed.", failed: true)
            }
            current.confirmation = PairingConfirmation(outcome: outcome, now: now, timeout: Self.pairingTimeout)
            pairing = current
            // The confirmation's own deadline runs from here; nothing else calls its tick.
            schedulePairingTimeout()
            pairingCode = outcome.code
            pairingMessage = "Check that your Mac shows the same code."
        case .confirm(let tag):
            guard var current = pairing, var confirmation = current.confirmation else { return }
            let actions = confirmation.receivedPeerConfirmation(tag, now: now)
            current.confirmation = confirmation
            pairing = current
            perform(actions)
        case .abort:
            endPairing("Pairing was cancelled on the Mac.", failed: true)
        case .offer:
            endPairing("Pairing failed.", failed: true)
        }
    }

    /// How long each pairing step may wait: the Mac's reveal after the offer, and both
    /// confirmations after the code is shown (PairingConfirmation's default).
    private static let pairingTimeout: TimeInterval = 120

    /// Without this, a Mac that stays connected but stops answering, or a code nobody
    /// answers, would hold `pairing` forever and refuse every later attempt.
    private func schedulePairingTimeout() {
        let attempt = pairingAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pairingTimeout + 1) { [weak self] in
            guard let self, self.pairingAttempt == attempt, var current = self.pairing else { return }
            guard var confirmation = current.confirmation else {
                _ = try? self.peripheral.send(PairingMessage.abort.encoded(), on: .control)
                return self.endPairing("Pairing timed out. Nothing was saved.", failed: true)
            }
            // Does nothing before the confirmation's own deadline (a step started later).
            let actions = confirmation.tick(now: self.now)
            current.confirmation = confirmation
            self.pairing = current
            self.perform(actions)
        }
    }

    private func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .sendConfirmation(let tag):
                _ = try? peripheral.send(PairingMessage.confirm(tag).encoded(), on: .control)
            case .store(let remoteStatic):
                guard (try? store.addPaired(publicKey: remoteStatic)) != nil else {
                    _ = try? peripheral.send(PairingMessage.abort.encoded(), on: .control)
                    endPairing("Pairing could not be saved on this iPhone. Nothing was paired.", failed: true)
                    continue
                }
                let client = DeviceIdentity.peerID(for: remoteStatic)
                if !pairedClients.contains(client) { pairedClients.append(client) }
                apply(gateway.handle(.clientPaired(client), now: now))
                window.recordSuccess()
                saveLedger()
                endPairing("Paired.", failed: false)
            case .abort:
                _ = try? peripheral.send(PairingMessage.abort.encoded(), on: .control)
                endPairing("Pairing failed. Nothing was saved.", failed: true)
            }
        }
    }

    private func endPairing(_ message: String, failed: Bool) {
        if failed {
            window.recordFailure(now: wallClock)
            saveLedger()
        }
        pairing = nil
        // D1.6: a link still up and unauthenticated gets a full authentication deadline again.
        apply(gateway.handle(.pairingInProgress(false), now: now))
        pairingCode = nil
        pairingMessage = message
        refreshPairingLock()
        if !running { peripheral.stopAdvertising() }
    }
}

/// What the gateway screen shows about traffic, from the SOCKS server's `ByteCounter`.
/// Totals count bytes exchanged with destinations since Start; nothing names them.
struct GatewayTraffic: Equatable {
    var downloadRate: Double = 0
    var uploadRate: Double = 0
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var openConnections = 0
}

/// The only mux port the gateway serves: its SOCKS5 server.
enum LocalProxySOCKS {
    static let port: UInt16 = 7890
}
