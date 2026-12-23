import Combine
import Foundation
import Network
import PassthroughCore
import TopspotBluetooth
import TopspotCore
import TopspotNetwork
import TopspotSecurity
import UIKit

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
/// authenticate again. A radio loss (an unsubscribe, or the held Mac subscribing again
/// before its unsubscribe is reported) closes BLE data and keeps the machine's bounded
/// control-loss grace for peer Wi-Fi or USB instead. A data link that fails is closed
/// and reported, and the mux waits for a resume on the next agreed link (D11).
///
/// Diagnostics (T1). A `TraceRecorder` keeps typed, redacted gateway events in memory;
/// it is exported only when the user shares it.
///
/// Status: not yet compiled on an Apple SDK.
final class GatewayController: ObservableObject {
    @Published private(set) var storageUnavailable = true
    @Published private(set) var running = false
    @Published private(set) var status: GatewaySessionStatus = .stopped
    @Published private(set) var cellularAvailable = false
    @Published private(set) var bluetooth: BluetoothAvailability = .unknown
    /// True while an authenticated, encrypted control session with the client is up.
    @Published private(set) var controlConnected = false
    @Published private(set) var activeClient: PeerID?
    @Published private(set) var activeTransport: TransportKind?
    /// Process-local UI generation only. Never derived from or exported with a peer identifier.
    @Published private(set) var liveConnectionID: UUID?
    @Published private(set) var awaitingTrafficAfterReturn = false
    /// P2.5: observed only by the screen's traffic rows, so a sample never re-renders the rest
    /// of the screen, and published only when a figure changed.
    let traffic = LiveValue(GatewayTraffic())
    @Published private(set) var pairedClients: [PeerID] = []
    @Published private(set) var pairingPhase: GatewayPairingPhase = .idle
    @Published private(set) var pairingMessage: String?
    /// True while failed attempts have paused pairing. The screen reads the time left from
    /// `pairingLockoutRemaining(at:)`; this only says to show it.
    @Published private(set) var pairingLocked = false

    private let store: DeviceStore
    private var identity: DeviceIdentity?
    private let peripheral = ControlPeripheral(queue: .main, restoreIdentifier: "topspot.gateway")
    private let dialer = PeerWiFiDialer(queue: .main)
    private let usbListener = USBDataListener(queue: .main)
    private let cellularMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    /// R7: runs every gateway event to completion and owns the machine's single wake (P2.2):
    /// an event posted while it handles one is queued (docs/GATEWAY-DRIVER.md).
    private let driver: GatewayDriver
    /// The gateway's state, read only: every event goes through `driver.post`.
    private var gateway: GatewayMachine { driver.machine }
    private var secure: SecureControlResponder?
    private var dataLinks: [TransportKind: SecureConnection] = [:]
    /// The BLE data session and its sealed backlog (docs/BLE-DATA-CHANNEL.md).
    private var bleData: BluetoothDataChannel?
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
    private var pairingConsent = GatewayPairingConsent()
    private let activity = GatewayActivity()
    private struct TrafficScope: Equatable {
        let connection: UUID
        let transport: TransportKind
    }
    private var trafficScope: TrafficScope?
    private var rateInterval = RelayRateInterval()
    private var sampler: Timer?
    private var bleFlowGate = BLEFlowTraceGate.recommended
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
    private var lifecycle: LifecycleTracer?
    private var backgrounded = false
    private var connectionAtDeparture: UUID?
    private var transferProgress = RelayProgressWindow()
    #if TOPSPOT_TRAFFIC_PIP
    weak var trafficMonitor: TrafficPiP?
    func trafficMovieTotals() -> (down: Int64, up: Int64) {
        let value = socks.counter.snapshot()
        return (down: value.rx, up: value.tx)
    }
    private var backgroundTraffic: BackgroundTraffic?
    @Published private(set) var lastBackgroundTraffic: BackgroundTraffic.Summary?
    #endif
    private var finishing: TransferFinish?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var trafficObservationTime: ContinuousClock.Instant { .now }
    /// The current sampler period (P2.2).
    private var samplerInterval: TimeInterval = 1
    /// Wall-clock seconds for the pairing window and its persisted ledger (gap 4): uptime
    /// restarts at boot, so a lockout measured in uptime would end early after a restart.
    private var wallClock: TimeInterval { Date().timeIntervalSince1970 }

    /// W2.3 recovery switches (`RecoverySettings.forThisBuild`): the control in release builds.
    static let recovery = RecoverySettings.forThisBuild

    init(store: DeviceStore = KeychainDeviceStore(service: (Bundle.main.bundleIdentifier ?? "topspot") + ".keys")) {
        self.store = store
        // Set last, before any @Published setter (which reads self) runs; the callbacks then
        // capture self weakly (the controller owns the driver).
        driver = GatewayDriver(machine: GatewayMachine(pairedClients: [], localTransports: [.bluetooth, .peerWiFi, .usb]),
                               scheduler: GatewayWakeScheduler(), clock: { ProcessInfo.processInfo.systemUptime })
        driver.onEffects = { [weak self] effects in self?.apply(effects) }
        // Traces posted with an event, and the tick's deadline traces (D1.5, D1.6).
        driver.onTrace = { [weak self] event in self?.record(event) }
        record(.lifecycle("launch"))
        record(.recovery(Self.recovery))
        recordStatusIfChanged()
        // A fresh process is never serving, so a Live Activity left by an earlier run is stale.
        activity.endAll()
        activity.currentSummary = { [weak self] in
            guard let self, self.running else { return nil }
            return self.summary()
        }
        wirePeripheral()
        cellularMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                let available = path.status == .satisfied
                // P2.5: a path update that leaves cellular as it was changes nothing (the machine
                // ignores it too), so it neither re-renders the screen nor runs the effects pass.
                guard available != self.cellularAvailable else { return }
                self.record(.cellular(available))
                self.cellularAvailable = available
                self.driver.post(.cellularChanged(available))
            }
        }
        retryStorage()
    }

    /// Retrying restores the saved credentials only; starting or pairing still requires
    /// a separate user action. Never replace the identity used by this process.
    func retryStorage() {
        guard identity == nil,
              let credentials = try? GatewayStoredCredentials.load(from: store, now: wallClock) else { return }
        window = PairingWindow(ledger: credentials.ledger)
        pairedClients = credentials.peers.sorted { $0.raw < $1.raw }
        for peer in pairedClients { driver.post(.clientPaired(peer)) }
        refreshPairingLock()
        identity = credentials.identity
        storageUnavailable = false
        cellularMonitor.start(queue: .main)
    }

    // MARK: App visibility

    /// One finite UIKit request per departure, never for advertising, an idle socket
    /// or a new transfer. Denial and expiration release the request, not the gateway.
    private final class TransferFinish {
        var id: UIBackgroundTaskIdentifier = .invalid
        let connectionsAtEntry: Int
        init(connections: Int) { connectionsAtEntry = connections }

        func end() {
            guard id != .invalid else { return }
            let token = id
            id = .invalid
            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(token) }
        }
    }

    @MainActor
    func enteredBackground() {
        guard !backgrounded else { return }
        backgrounded = true
        // A departure without a live relay is still a new visit, not the previous trial.
        connectionAtDeparture = nil
        #if TOPSPOT_TRAFFIC_PIP
        backgroundTraffic = nil
        lastBackgroundTraffic = nil
        #endif
        guard running else { return }
        driver.post(.background)
        guard let liveConnectionID else { return }
        connectionAtDeparture = liveConnectionID
        let snapshot = socks.counter.snapshot()
        let instant = ContinuousClock.now
        #if TOPSPOT_TRAFFIC_PIP
        backgroundTraffic = BackgroundTraffic(at: instant, rx: snapshot.rx, tx: snapshot.tx)
        #endif
        let moving = transferProgress.moving(at: instant, rx: snapshot.rx, tx: snapshot.tx)
        guard gateway.canFinishTransfer(openConnections: snapshot.active, newConnections: 0, progressing: moving) else { return }
        let request = TransferFinish(connections: snapshot.totalConnections)
        finishing = request
        request.id = UIApplication.shared.beginBackgroundTask(withName: "Finish relay transfer") { [weak self] in
            // End this exact token even if the owner disappeared or another task began.
            if self?.finishing === request { self?.finishing = nil }
            request.end()
        }
        // Expiration/retirement can win even if UIKit has not returned its token yet.
        if finishing !== request { request.end() }
        else if request.id == .invalid { finishing = nil }
    }

    // Like the rest of the adapter, driver effects and samples run on the main queue.
    private func endTransferFinish() {
        guard let request = finishing else { return }
        finishing = nil
        request.end()
    }

    func returnedToForeground() {
        guard backgrounded else { return }
        backgrounded = false
        let departure = connectionAtDeparture
        connectionAtDeparture = nil
        #if TOPSPOT_TRAFFIC_PIP
        lastBackgroundTraffic = backgroundTraffic?.finish(at: .now)
        backgroundTraffic = nil
        #endif
        endTransferFinish()
        guard running else { return }
        driver.post(.foreground)
        sample()
        // A retained socket is not proof of progress. Idle alone is not failure either.
        awaitingTrafficAfterReturn = departure != nil && departure == liveConnectionID
    }

    /// Run after effect cleanup and before publishing the new client. Healthy
    /// same-client handoffs retain their identity; an actual gap, including a
    /// same-kind BLE re-arm awaiting its handshake, retires the old generation.
    private func syncLiveConnection() {
        let hasBoundPath = gateway.active.map { kind in
            streams[kind] != nil && (kind != .bluetooth || bleData?.isEstablished == true)
        } ?? false
        let live = running && gateway.client != nil && hasBoundPath
        guard live != (liveConnectionID != nil) || (live && activeClient != gateway.client) else { return }
        connectionAtDeparture = nil
        endTransferFinish()
        #if TOPSPOT_TRAFFIC_PIP
        // A backgrounded view may not redraw or tick again. End the player
        // while retiring its connection rather than waiting for SwiftUI.
        if liveConnectionID != nil {
            MainActor.assumeIsolated { trafficMonitor?.stop() }
        }
        backgroundTraffic = nil
        if lastBackgroundTraffic != nil { lastBackgroundTraffic = nil }
        #endif
        assignIfChanged(\.awaitingTrafficAfterReturn, false)
        transferProgress = RelayProgressWindow()
        if live {
            let snapshot = socks.counter.snapshot()
            _ = transferProgress.record(at: .now, rx: snapshot.rx, tx: snapshot.tx)
        }
        liveConnectionID = live ? UUID() : nil
    }

    // MARK: User actions

    func start() {
        guard identity != nil, !running else { return }
        // iOS exposes no public signal for a cable to a Mac; the Mac detects it through
        // usbmuxd and USB is used only when the user selects it there.
        driver.post(.usbAttachment(true))
        #if TOPSPOT_TRAFFIC_PIP
        lastBackgroundTraffic = nil; backgroundTraffic = nil
        #endif
        socks.counter.reset()
        rateInterval = RelayRateInterval()
        traffic.set(GatewayTraffic())
        try? socks.start()
        running = true
        record(.recovery(Self.recovery))
        driver.post(.userStart)
        activity.start()
        startSampling()
        // A Mac that subscribed while stopped (for pairing) now gets a control session.
        if bluetoothCentral != nil, !quarantined { beginControlSession() }
    }

    /// Ends every client session and data path, the mux, the SOCKS server and the Live
    /// Activity, whatever state the session was in.
    func stop() {
        guard running else { return }
        endTransferFinish()
        connectionAtDeparture = nil
        #if TOPSPOT_TRAFFIC_PIP
        lastBackgroundTraffic = nil; backgroundTraffic = nil
        #endif
        driver.post(.userStop)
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
        // An explicit new window can allow a formerly removed Mac, but must not
        // lift the revocation fence on an exchange already in progress.
        guard identity != nil, pairing == nil else { return }
        let opened = window.open(now: wallClock)
        refreshPairingLock()
        guard opened else {
            // The pairing screen shows the time left while `pairingLocked` is set.
            pairingPhase = .idle
            pairingMessage = nil
            return
        }
        guard saveLedger() else {
            window.close()
            pairingStorageUnavailable()
            return
        }
        pairingConsent.openNewWindow()
        if let until = window.openUntil {
            pairingPhase = .discoverable(until: Date(timeIntervalSince1970: until))
        }
        pairingMessage = nil
        advertiseWithIdentity()
        // A window that lapses unused while stopped must not leave BLE advertising on: nothing
        // else stops it (an exchange that starts ends through `endPairing`, which does).
        let until = window.openUntil
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, (until ?? 0) - wallClock) + 1) { [weak self] in
            guard let self, self.window.openUntil == until, !self.running, self.pairing == nil,
                  !self.window.isOpen(now: self.wallClock) else { return }
            self.peripheral.stopAdvertising()
        }
    }

    /// Seconds until pairing is possible again, in wall-clock time like the window and its
    /// saved record (gap 4); 0 when pairing is not paused.
    func pairingLockoutRemaining(at date: Date = Date()) -> TimeInterval {
        window.remainingLockout(now: date.timeIntervalSince1970)
    }

    private func refreshPairingLock() {
        assignIfChanged(\.pairingLocked, window.isLocked(now: wallClock))
    }

    func answerPairingCode(matches: Bool) {
        confirm { $0.userAnswered(codesMatch: matches, now: now) }
    }

    /// Removes a Mac: its stored key, any live or held session, its data links and its mux.
    func revoke(_ client: PeerID) {
        guard identity != nil else { return }
        if pairingConsent.revoke(client) { cancelRevokedPairing() }
        record(.lifecycle("pairingRevoked"))  // T1.4: live access ends even if the Keychain refuses
        let keyRemoved = (try? store.revoke(client)) != nil
        // The machine no longer accepts this Mac for the rest of this run, and replacing the
        // responder's keys ends a live session with it at once (gap 7).
        let wasControlPeer = secure?.replaceAllowedKeys(allowedKeys(excluding: client)) == .ended(client)
        let wasCurrentClient = gateway.client == client
        driver.post(.clientRevoked(client))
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

    var diagnosticsEntryCount: Int { trace.count }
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
            self.assignIfChanged(\.bluetooth, availability)
            // CoreBluetooth stops the restored advertisement when powered on and not
            // requested. Also remove its stale service after the delegate returns.
            if availability == .poweredOn, self.identity == nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.identity == nil, self.bluetooth == .poweredOn else { return }
                    self.peripheral.stop()
                }
            }
        }
        peripheral.onClientSubscribed = { [weak self] central in
            guard let self, self.identity != nil else { return }
            // SECURITY.md gap 12 (app side, D31): `ControlPeripheral` holds one central and
            // ignores another's subscription, so a subscription while one is held is that same
            // central subscribing again before, or without, its unsubscribe being reported. The
            // peripheral now treats that as the old link's loss (worker CG): it reports
            // `onClientGone` (so `controlLinkGone` has already run and `bluetoothCentral` is nil
            // here) and resets its flow at the new link's first subscription, before any of its
            // fragments arrive. This check stays as a backstop, so the machine always sees a
            // loss before the new link's `controlConnected` (its D31 handling stays as the last
            // one). `markClientLossReported()` must not be called here, or the new link's writes
            // would be ignored.
            if self.bluetoothCentral != nil { self.controlLinkGone() }
            self.bluetoothCentral = central
            self.quarantined = false
            // While stopped, a subscriber may only pair (and only inside an open window).
            if self.running { self.beginControlSession() }
        }
        peripheral.onClientGone = { [weak self] _ in
            guard let self, self.identity != nil else { return }
            self.controlLinkGone()
        }
        peripheral.onMessage = { [weak self] channel, bytes in self?.received(bytes, on: channel) }
        peripheral.onDataSpace = { [weak self] in self?.bleData?.drain() }
        peripheral.onProtocolError = { [weak self] _ in
            guard let self, self.identity != nil else { return }
            // The flow is failed and cannot recover without a reset of both ends.
            self.endClientSession()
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

    /// Stored keys of Macs the machine still takes as paired (none revoked in this run), less `removed`.
    private func allowedKeys(excluding removed: PeerID? = nil) -> [Data] {
        ((try? store.pairedKeys()) ?? []).filter {
            let peer = DeviceIdentity.peerID(for: $0)
            return peer != removed && gateway.pairedClients.contains(peer)
        }
    }

    /// The BLE control link ended by radio: the client unsubscribed, Bluetooth changed state or
    /// the held central subscribed again (`onClientGone`; gap 12, the peripheral reports that
    /// before resetting its flow), or, as a backstop, a new link subscribed while one was still
    /// held (`onClientSubscribed`). Not a protocol failure, so the link is not reset and
    /// peer Wi-Fi, USB and the mux are kept: the machine's bounded grace covers them and the
    /// same Mac may authenticate again.
    private func controlLinkGone() {
        bluetoothCentral = nil
        quarantined = false
        secure = nil
        controlProven = false
        if pairing != nil { endPairing("The Mac disconnected.", failed: true) }
        // BLE data rides this same connection, so it ended with it. Close it and tell
        // the machine before the control loss, in the same order as endClientSession:
        // the grace then covers only a data link that is really still up (peer Wi-Fi
        // or USB), and BLE's stream, backlog and arm do not linger through it. With
        // BLE active and nothing else, the machine ends the session at once.
        if hasPath(.bluetooth) { closeAndReport(.bluetooth) }
        // A radio loss keeps the machine's bounded grace for live data.
        driver.post(.controlLost)
    }

    private func beginControlSession() {
        guard let identity else { return }
        secure = SecureControlResponder(identity: identity, pairedPublicKeys: allowedKeys())
        controlProven = false
        driver.post(.controlConnected)
    }

    private func received(_ bytes: Data, on channel: BLEChannel) {
        guard identity != nil, !quarantined else { return }
        if channel == .data { return receivedBluetoothData(bytes) }
        if PairingMessage.isPairing(bytes) { return receivedPairing(bytes) }
        guard var link = secure else { return }
        do {
            switch try link.receive(bytes) {
            case .reply(let reply):
                secure = link
                // A handshake answer that cannot be queued leaves a session the Mac can never use.
                guard (try? peripheral.send(reply, on: .control)) == true, link.peer != nil else { return endClientSession() }
                // Not yet authenticated: a replayed message 1 also gets this far. The Mac
                // sends its capabilities and settings sealed straight after the handshake,
                // and the first one that opens proves it holds the key.
            case .control(let plaintext):
                secure = link
                guard let peer = link.peer else { return endClientSession() }
                guard !controlProven else { return receivedControl(plaintext, from: peer) }
                controlProven = true
                // R7: read on once the machine has handled the authentication, even if this
                // message arrived inside a driver pass.
                driver.post(.clientAuthenticated(peer)) { [weak self] in self?.receivedControl(plaintext, from: peer) }
            }
        } catch {
            // Unknown Mac, tampering or replay: end the session.
            endClientSession()
        }
    }

    /// Opened control from the Mac, once the machine has heard of its authentication.
    private func receivedControl(_ plaintext: Data, from peer: PeerID) {
        // The authentication's own pass may have ended the session (a control queue too full
        // for the capability advert); `then` runs before the loss that pass queued is handled.
        guard !quarantined else { return }
        // Not running, revoked, or another Mac while a session is held: the
        // machine did not take this peer, so it gets no control at all.
        guard peer == gateway.client else { return endClientSession() }
        // B2.3 (not yet compiled): sealed BLE credit grants go to the flow, and the Mac's
        // advert decides whether grants travel sealed or, for an older Mac, in plaintext.
        if BLECreditGrant.isGrant(plaintext) { return peripheral.receiveSealedCredit(plaintext) }
        // Malformed control ends the session.
        guard let message = try? ControlCodec.decode(plaintext) else { return endClientSession() }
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
        driver.post(.received(message))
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
        // Inside a driver pass (a control message that could not be queued) these are queued
        // behind it, in this order (R7).
        for kind in TransportKind.allCases where hasPath(kind) { closeAndReport(kind) }
        driver.post(.controlLost)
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
        if hasPath(.bluetooth) { closeAndReport(.bluetooth) }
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
            if self.running || self.window.isOpen(now: self.wallClock) { self.advertiseWithIdentity() }
        }
    }

    private func advertiseWithIdentity() {
        guard identity != nil else { return }
        peripheral.startAdvertising()
    }

    // MARK: Gateway effects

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
                advertiseWithIdentity()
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
            case .wake:
                // Never passed: GatewayDriver schedules the wake after this pass, posts the tick
                // and traces its missed deadlines (P2.2, D1.5, D1.6).
                break
            }
        }
        // A mux carries one client's streams; any change of client, or the end of the
        // session, ends it so no later peer can resume them.
        if muxOwner != nil, gateway.client != muxOwner { endMux() }
        syncLiveConnection()
        syncTrafficScope()
        refreshPublished()
        if !controlConnected || activeTransport == nil || !cellularAvailable { endTransferFinish() }
        followClient()
        recordStatusIfChanged()
        activity.update(summary())
        if controlBroken { endClientSession() }
    }

    /// P2.5: runs after every effects pass (each control message and demand reading), so each
    /// value is assigned only when it changed; an unchanged pass re-renders nothing.
    private func refreshPublished() {
        assignIfChanged(\.status, gateway.status)
        assignIfChanged(\.activeClient, gateway.client)
        assignIfChanged(\.activeTransport, gateway.active)
        if gateway.active == nil { assignIfChanged(\.awaitingTrafficAfterReturn, false) }
        assignIfChanged(\.controlConnected, controlProven && gateway.controlUp && gateway.client != nil && secure?.isEstablished == true)
        // P2.4 (docs/RADIO.md): low connection latency while the link is being set up or BLE
        // carries data, power-saving latency when BLE only carries control.
        peripheral.prefersLowLatency = !controlProven || gateway.armed == .bluetooth || gateway.active == .bluetooth
        activity.observeControl(peer: activeClient, authenticated: controlConnected)
    }

    var readout: GatewayReadout {
        GatewayReadout(relayPresentationStatus, cellularAvailable: cellularAvailable)
    }

    var relayPresentationStatus: GatewaySessionStatus {
        let status = gateway.status
        // The machine can name the old BLE slot while its replacement is still
        // handshaking. Do not describe it as an established relay or retain its sample.
        if case .serving(let peer, _) = status, liveConnectionID == nil {
            return .clientConnected(peer)
        }
        return status
    }

    private func summary() -> GatewaySummary {
        GatewaySummary(clients: gateway.client == nil ? 0 : 1,
                       transport: liveConnectionID == nil ? nil : gateway.active, health: readout.health,
                       bytesPerSecond: traffic.value.rates.map { $0.down + $0.up } ?? 0,
                       sessionBytes: traffic.value.downloaded + traffic.value.uploaded)
    }

    // MARK: Traffic

    /// P2.5: with no authenticated client no byte can move (the mux ends with its client) and
    /// no report can go out, so a reading is needed only to keep the Live Activity from
    /// reading stale (`GatewayActivity` refreshes it at most once a minute, stale after 2).
    private static let unattendedSampleInterval = DemandMeterConfiguration.unattendedInterval

    /// Samples the SOCKS server's byte counter while running: at the gateway's interval while
    /// a client is there, every `unattendedSampleInterval` otherwise. A timer only fires
    /// while the process runs; it never keeps the app awake.
    private func startSampling() {
        stopSampling()
        bleFlowGate.reset()
        startSampler(every: gateway.client == nil ? Self.unattendedSampleInterval : 1)
    }

    /// P2.2: a repeating sampler at `interval`, replacing any earlier one. Tolerance stays at or
    /// below 0.5 s so an idle reading stays inside the gateway's 5 s gap rule; an unattended
    /// reading reports nothing, so it takes 10 %.
    private func startSampler(every interval: TimeInterval) {
        sampler?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = interval == Self.unattendedSampleInterval ? 3 : (interval > 1 ? 0.5 : 0.25)
        RunLoop.main.add(timer, forMode: .common)
        sampler = timer
        samplerInterval = interval
    }

    private func stopSampling() {
        sampler?.invalidate()
        sampler = nil
    }

    /// Scope display measurements to the bound relay and its cellular egress.
    /// A healthy transport handoff preserves the UI connection but not its rate.
    /// Bluetooth control grace alone can leave the same data path flowing.
    private func syncTrafficScope() {
        let scope: TrafficScope?
        if cellularAvailable, let liveConnectionID, let transport = gateway.active {
            scope = TrafficScope(connection: liveConnectionID, transport: transport)
        } else {
            scope = nil
        }
        guard scope != trafficScope else { return }
        trafficScope = scope
        rateInterval = RelayRateInterval()
        traffic.update { $0.rates = nil }
        #if TOPSPOT_TRAFFIC_PIP
        MainActor.assumeIsolated { trafficMonitor?.resetTrafficMeasurement() }
        #endif
    }

    private func sample() {
        let sampledAt = trafficObservationTime
        let snapshot = socks.counter.snapshot()
        #if TOPSPOT_TRAFFIC_PIP
        if backgrounded, backgroundTraffic != nil {
            MainActor.assumeIsolated {
                let app = UIApplication.shared
                guard app.applicationState == .background else { return }
                let video = trafficMonitor?.showingVideo == true
                backgroundTraffic?.observe(at: .now, rx: snapshot.rx, tx: snapshot.tx, video: video,
                                           protectedData: app.isProtectedDataAvailable, finishing: finishing != nil)
            }
        }
        #endif
        let progressing = liveConnectionID != nil && transferProgress.record(at: .now, rx: snapshot.rx, tx: snapshot.tx)
        if progressing { assignIfChanged(\.awaitingTrafficAfterReturn, false) }
        if let finishing, !gateway.canFinishTransfer(
            openConnections: snapshot.active,
            newConnections: snapshot.totalConnections == finishing.connectionsAtEntry ? 0 : 1,
            progressing: progressing
        ) { endTransferFinish() }
        var rates = traffic.value.rates
        if trafficScope != nil {
            switch rateInterval.read(at: sampledAt, down: snapshot.rx, up: snapshot.tx) {
            case .unchanged: break // A duplicate callback is not a fresh observation.
            case .unavailable:
                rates = nil
                activity.recordTrafficBaseline(now: now)
            case .measured(let down, let up):
                rates = .init(down: down, up: up)
                activity.observeTraffic(down: down, up: up, now: now)
            }
        } else { rates = nil }
        traffic.set(GatewayTraffic(rates: rates,
                                   downloaded: snapshot.rx, uploaded: snapshot.tx, openConnections: snapshot.active))
        // Reports what only the gateway sees (D18): cumulative bytes from the Internet and the
        // queue toward the Mac, read only while BLE carries data (peer Wi-Fi and USB socket
        // buffers are not visible here). The machine reports only to the authenticated client
        // that advertised the feature, at most once a second. A reading runs the effects pass,
        // which updates the Live Activity (P2.5: once); with no client there is no reading.
        let sampled = driver.sampleDemand(bytesFromInternet: snapshot.rx) {
            let flow = peripheral.flowMetrics
            return (bytes: flow.queuedDataBytes + (bleData?.backlogBytes ?? 0), oldestAge: flow.oldestQueuedAge)
        }
        if !sampled { activity.update(summary()) }
        // T1.4: cumulative BLE flow counters, only when they changed (BLEFlowTraceGate).
        let flowSample = BLEFlowSample(peripheral.flowMetrics)
        if bleFlowGate.shouldRecord(flowSample, now: now) { record(.bleFlow(flowSample)) }
        // P2.2: read every 4 s while the gateway is idle or sends no reports; P2.5: every 30 s
        // with no client.
        let next = driver.sampleInterval(unattended: Self.unattendedSampleInterval)
        if next != samplerInterval, sampler != nil { startSampler(every: next) }
    }

    /// P2.5: moves the sampler between the gateway's interval and the unattended one
    /// as soon as a client authenticates or goes, not at the next reading.
    private func followClient() {
        guard sampler != nil, (gateway.client == nil) != (samplerInterval == Self.unattendedSampleInterval) else { return }
        startSampler(every: gateway.client == nil ? Self.unattendedSampleInterval : gateway.recommendedSampleInterval)
    }

    // MARK: Data links

    private func arm(_ kind: TransportKind) {
        guard let identity, let control = secure, let sessionHash = control.sessionHash, let client = gateway.client,
              control.peer == client, let clientKey = try? store.publicKey(for: client) else {
            // Nothing can be bound without the client's session and stored key; release the arm.
            // R7: queued behind the rest of the pass that armed it, with its trace.
            return driver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
        }
        switch kind {
        case .peerWiFi:
            // The dialer tries every advertisement carrying the session tag until one completes
            // the bound handshake, so a copied advertisement cannot block peer Wi-Fi.
            dialer.onBound = { [weak self] link in self?.adopt(link, kind: .peerWiFi) }
            dialer.onDial = { [weak self] direct in self?.record(.lifecycle(direct ? "peerDirectDial" : "peerBrowseDial")) }
            dialer.onAttemptFailed = { [weak self] reason, observed in
                self?.record(.lifecycle("peerAttempt-" + reason.rawValue))
                if let observed { self?.record(.pathObserved(observed, for: .peerWiFi)) }
            }
            dialer.onExhausted = { [weak self] reason in
                self?.record(.lifecycle("peerSearch-" + reason.rawValue))
                self?.linkFailed(.peerWiFi)
            }
            dialer.start(sessionHash: sessionHash) {
                try SecureStreamSession(responder: identity, clientKey: clientKey, sessionHash: sessionHash, armed: .peerWiFi)
            }
        case .usb:
            // Up to four loopback handshakes at once; the first whose key confirmation opens
            // binds (S1.4), so another app's stalled connection cannot hold the USB slot.
            usbListener.onBound = { [weak self] link in self?.adopt(link, kind: .usb) }
            usbListener.onAttemptFailed = { [weak self] _, observed in if let observed { self?.record(.pathObserved(observed, for: .usb)) } }
            // A listener that fails before any link bound leaves the arm with nothing to bind.
            usbListener.onFailure = { [weak self] _ in
                guard let self, self.dataLinks[.usb] == nil else { return }
                self.record(.lifecycle("listenerFailed"))
                self.linkFailed(.usb)
            }
            do {
                try usbListener.start {
                    try SecureStreamSession(responder: identity, clientKey: clientKey, sessionHash: sessionHash, armed: .usb)
                }
            } catch {
                record(.lifecycle("listenerFailed"))
                linkFailed(.usb)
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
                // R7: queued behind the rest of the pass that armed it, with its trace.
                return driver.post(.dataLinkClosed(.bluetooth), tracing: [.dataLinkFailed(.bluetooth)])
            }
            // Bounded like the other links (D20): not ready by the deadline, the arm fails.
            session.readyDeadline = now + Self.bluetoothReadyTimeout
            // The responder writes nothing before message 1, so there is nothing to drain yet.
            bleData = BluetoothDataChannel(session: session) { [peripheral = self.peripheral] in
                (try? peripheral.send($0, on: .data)) == true
            }
            bluetoothArm &+= 1
            let generation = bluetoothArm
            // Only this stream may use or close the BLE path. Its close is like a peer Wi-Fi or
            // USB link closing under the mux: close and report it.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.linkFailed(.bluetooth) })
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothReadyTimeout) { [weak self] in
                guard let self, self.bluetoothArm == generation, let channel = self.bleData, !channel.isEstablished else { return }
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
        dataLinks[kind] = link
        streams[kind] = RecordByteStream(link: link)
        link.onEvent = { [weak self, weak link] event in
            // Every callback, including data, belongs to one particular link, not to
            // whichever replacement happens to occupy the same transport kind now.
            guard let self, let link, self.dataLinks[kind] === link else { return }
            switch event {
            case .ready: self.linkReady(kind, path: link.acceptedPath)
            case .pathRejected(let observed):
                // Wrong interface (for example infrastructure Wi-Fi instead of AWDL).
                self.record(.pathObserved(observed, for: kind))
                self.linkFailed(kind)
            case .closed: self.linkFailed(kind)
            case .data(let bytes): self.deliver(bytes, on: kind)
            }
        }
        linkReady(kind, path: link.acceptedPath)
    }

    /// A data link finished its bound handshake: trace it, tell the machine, and run the mux
    /// on it if it is the active link.
    private func linkReady(_ kind: TransportKind, path: ObservedPath? = nil) {
        var traces: [TraceEvent] = []
        if let path { traces.append(.pathAccepted(path, for: kind)) }  // T1.4
        traces.append(.dataLinkReady(kind))
        // R7: the mux starts once the machine has bound the link, even inside a driver pass.
        driver.post(.dataLinkBound(kind), tracing: traces) { [weak self] in
            guard let self, self.gateway.active == kind else { return }
            self.startMux(on: kind)
        }
    }

    /// A record for the mux, or the Mac's stream positions when a resume is awaited.
    private func deliver(_ record: Data, on kind: TransportKind) {
        if awaitingResume == kind { resume(kind, with: record) } else { streams[kind]?.deliver(record) }
    }

    /// A data link failed or broke protocol: close it, tell the machine, and leave the
    /// mux suspended for a resume on the next agreed link.
    private func linkFailed(_ kind: TransportKind) {
        closeAndReport(kind, tracing: [.dataLinkFailed(kind)])
    }

    /// Closes a data path at once and tells the machine it is gone; `traces` are recorded just
    /// before the machine hears it. Inside a driver pass the report is queued behind it (R7).
    private func closeAndReport(_ kind: TransportKind, tracing traces: [TraceEvent] = []) {
        close(kind)
        driver.post(.dataLinkClosed(kind), tracing: traces)
    }

    /// Starts the mux on a newly bound link, or continues the existing one: detach the
    /// old link, send this side's positions first, then resume when the Mac answers.
    private func startMux(on kind: TransportKind) {
        guard let stream = streams[kind], let sessionHash = secure?.sessionHash, let client = gateway.client else { return }
        if let mux, !mux.isClosed, muxOwner == client {
            if let old = muxTransport, old != kind { detach(old) }
            awaitingResume = kind
            mux.streamStates { [weak self, weak mux] states in
                guard let record = try? ResumeRecord.encode(states.map(StreamPosition.init)) else { return }
                DispatchQueue.main.async { [weak self, weak mux] in
                    // Only on the link this resume is for: a later link of the same kind sends its
                    // own positions, and a second record there would reach the Mac's mux as data.
                    guard let self, let mux, self.mux === mux, !mux.isClosed,
                          self.awaitingResume == kind, self.streams[kind] === stream else { return }
                    if kind == .bluetooth { self.sendBluetoothData(record) } else { self.dataLinks[kind]?.send(record) }
                }
            }
            return
        }
        endMux()
        let newMux = Mux(transport: stream, isOpener: false, queue: muxQueue,
                         sessionID: MuxSession.id(for: sessionHash), resumable: true)
        newMux.onOpen = { [weak self, weak newMux] port, muxStream in
            guard port == MuxSession.socksPort else { muxStream.cancel(); return }
            // OPEN arrives on the mux queue. Commit handler creation on the same queue
            // as stop/revoke/adoption so a queued OPEN cannot outlive its own session.
            DispatchQueue.main.async {
                // Control-loss grace preserves established streams, not new admissions.
                guard let self, let newMux, !newMux.isClosed, self.running, self.controlConnected, self.mux === newMux,
                      self.muxOwner == client, self.gateway.client == client else {
                    muxStream.cancel()
                    return
                }
                self.socks.accept(muxStream)
            }
        }
        newMux.onClose = { [weak self, weak newMux] _ in
            DispatchQueue.main.async {
                guard let self, let newMux, self.mux === newMux else { return }
                // Its old transport may already have closed while a new authenticated
                // link awaits this mux's positions. Nothing can resume a terminal mux.
                // Retire that candidate rather than leaving a bound link with no reader.
                let kind = self.awaitingResume ?? self.muxTransport
                self.mux = nil
                self.muxTransport = nil
                self.muxOwner = nil
                self.awaitingResume = nil
                if let kind, self.streams[kind] != nil { self.linkFailed(kind) }
            }
        }
        newMux.start()
        mux = newMux
        muxTransport = kind
        muxOwner = client
    }

    private func resume(_ kind: TransportKind, with record: Data) {
        awaitingResume = nil
        guard let mux, !mux.isClosed, muxOwner == gateway.client, let stream = streams[kind],
              let positions = try? ResumeRecord.decode(record) else {
            // An impossible or malformed resume is a data-link protocol failure.
            endMux()
            return linkFailed(kind)
        }
        let count = positions.count
        muxTransport = kind
        // Mux validates that it is still live on its own queue. A queued resume
        // request is not evidence that the mux accepted the handoff.
        mux.resume(on: stream, peerStreams: positions.map(\.muxState))
        mux.queue.async { [weak self, weak mux] in
            guard let mux, !mux.isClosed, !mux.isSuspended else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !mux.isClosed, !mux.isSuspended, self.mux === mux,
                      self.muxTransport == kind, self.streams[kind] === stream else { return }
                self.record(.resume(streams: count))
            }
        }
    }

    private func endMux() {
        mux?.close()
        mux = nil
        muxTransport = nil
        muxOwner = nil
        awaitingResume = nil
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
            dialer.onDial = nil
            dialer.onExhausted = nil
        case .usb:
            usbListener.stop()
            usbListener.onBound = nil
            usbListener.onAttemptFailed = nil
            usbListener.onFailure = nil
        case .bluetooth:
            bleData?.close()
            bleData = nil
            // B2.4: no boundary is agreed here, so only data not yet released to the radio is
            // dropped; a message already being sent finishes, and the Mac drops it.
            peripheral.cancelPendingData()
        }
        dataLinks.removeValue(forKey: kind)?.close()
    }

    private func receivedBluetoothData(_ bytes: Data) {
        guard let channel = bleData else { return }
        // Failed handshake, tampering, replay, a missed deadline or a backlog overflow on the BLE
        // data path. The channel writes its output (the reply) before it returns, and returns
        // nothing if that write closed the path (a flow failure), so a closed session is not
        // reported ready, as on the Mac.
        guard let inbound = try? channel.receive(bytes, now: now) else { return linkFailed(.bluetooth) }
        if inbound.becameEstablished { linkReady(.bluetooth) }
        // Delivery can close the path, or replace it with a new arm: stop there.
        for record in inbound.records where bleData === channel { deliver(record, on: .bluetooth) }
    }

    /// A session refusal or a backlog overflow closes and reports the path; the channel throws
    /// each failure once, so this runs at most once per session.
    private func sendBluetoothData(_ bytes: Data) {
        do { try bleData?.send(bytes) } catch { linkFailed(.bluetooth) }
    }

    // MARK: Trace

    private func record(_ event: TraceEvent, at time: TimeInterval? = nil) {
        trace.record(event, now: time ?? now)
    }

    private func recordStatusIfChanged() {
        trace.recordGatewayStatus(of: gateway, now: now)
    }

    // MARK: Pairing

    private func receivedPairing(_ bytes: Data) {
        guard let identity, let message = try? PairingMessage(decoding: bytes) else { return }
        switch message {
        case .commit(let commitment):
            guard pairing == nil else { return sendPairing(.abort) }
            switch GatewayPairingStart.prepare(commitment: commitment, identity: identity, window: &window,
                                               now: wallClock, store: store) {
            case .refused:
                sendPairing(.abort)
            case .storageUnavailable:
                sendPairing(.abort)
                pairingStorageUnavailable()
            case .invalidCommitment:
                endPairing("Pairing failed.", failed: true)
            case .ready(let responder, let offer):
                pairing = (responder, nil)
                pairingPhase = .exchanging
                pairingMessage = nil
                // D1.6: the exchange holds this link, so its authentication deadline is suspended
                // until the pairing ends; without this the gateway drops the link after 10 s.
                driver.post(.pairingInProgress(true))
                pairingAttempt &+= 1
                schedulePairingTimeout()
                sendPairing(.offer(offer))
            }
        case .reveal(let reveal):
            guard var current = pairing, current.confirmation == nil else { return }
            guard let outcome = try? current.responder.finish(reveal: reveal) else { return endPairing("Pairing failed.", failed: true) }
            let peer = DeviceIdentity.peerID(for: outcome.remoteStatic)
            guard pairingConsent.bindRevealedPeer(peer) else { return cancelRevokedPairing() }
            current.confirmation = PairingConfirmation(outcome: outcome, now: now, timeout: Self.pairingTimeout)
            pairing = current
            // The confirmation's own deadline runs from here; nothing else calls its tick.
            schedulePairingTimeout()
            pairingPhase = .compare(outcome.code)
        case .confirm(let tag):
            confirm { $0.receivedPeerConfirmation(tag, now: now) }
        case .abort:
            endPairing("Pairing was cancelled on the Mac.", failed: true)
        case .offer:
            endPairing("Pairing failed.", failed: true)
        }
    }

    /// How long each pairing step may wait: the Mac's reveal after the offer, and both
    /// confirmations after the code is shown (PairingConfirmation's default).
    private static let pairingTimeout: TimeInterval = 120

    private func cancelRevokedPairing() {
        sendPairing(.abort)
        endPairing("Pairing cancelled because this Mac was removed.", failed: false)
    }

    private func pairingStorageUnavailable() {
        pairingPhase = .idle
        pairingMessage = "Pairing is unavailable: this iPhone could not save its pairing record. Try again."
        if !running { peripheral.stopAdvertising() }
    }

    /// Without this, a Mac that stays connected but stops answering, or a code nobody
    /// answers, would hold `pairing` forever and refuse every later attempt.
    private func schedulePairingTimeout() {
        let attempt = pairingAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pairingTimeout + 1) { [weak self] in
            guard let self, self.pairingAttempt == attempt, let current = self.pairing else { return }
            guard current.confirmation != nil else {
                self.sendPairing(.abort)
                return self.endPairing("Pairing timed out. Nothing was saved.", failed: true)
            }
            // Does nothing before the confirmation's own deadline (a step started later).
            self.confirm { $0.tick(now: self.now) }
        }
    }

    private func sendPairing(_ message: PairingMessage) {
        _ = try? peripheral.send(message.encoded(), on: .control)
    }

    /// Runs one step of the code confirmation and performs what it asks for.
    private func confirm(_ step: (inout PairingConfirmation) -> [PairingConfirmation.Action]) {
        guard var current = pairing, var confirmation = current.confirmation else { return }
        let actions = step(&confirmation)
        current.confirmation = confirmation
        pairing = current
        if case .awaitingPeer = confirmation.state, case .compare(let code) = pairingPhase {
            pairingPhase = .waitingForMac(code: code)
        }
        perform(actions)
    }

    private func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .sendConfirmation(let tag):
                sendPairing(.confirm(tag))
            case .store(let remoteStatic):
                let client = DeviceIdentity.peerID(for: remoteStatic)
                guard pairingConsent.allowsCompletion(for: client) else { return cancelRevokedPairing() }
                guard (try? store.addPaired(publicKey: remoteStatic)) != nil else {
                    sendPairing(.abort)
                    endPairing("Pairing could not be saved on this iPhone. Nothing was paired.", failed: true)
                    continue
                }
                if !pairedClients.contains(client) { pairedClients.append(client) }
                driver.post(.clientPaired(client))
                window.recordSuccess()
                saveLedger()
                endPairing("Paired.", failed: false)
            case .abort:
                sendPairing(.abort)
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
        pairingConsent.finishAttempt()
        // D1.6: a link still up and unauthenticated gets a full authentication deadline again.
        driver.post(.pairingInProgress(false))
        pairingPhase = .idle
        pairingMessage = message
        refreshPairingLock()
        if !running { peripheral.stopAdvertising() }
    }
}

/// P2.2: the gateway driver's single wake on the shared `WakeTimer`; a new request replaces the
/// pending one. A separate object, so the driver does not retain the controller. Its clock is
/// the controller's `now`.
private final class GatewayWakeScheduler: WakeScheduler {
    private let timer = WakeTimer()

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        timer.schedule(at: time, now: ProcessInfo.processInfo.systemUptime, fire)
    }
}

/// What the gateway screen shows about traffic, from the SOCKS server's `ByteCounter`.
/// Totals count bytes exchanged with destinations since Start; nothing names them.
struct GatewayTraffic: Equatable {
    struct Rates: Equatable {
        let down: Double
        let up: Double
    }
    /// A missing interval is not a measured 0 B/s.
    var rates: Rates?
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var openConnections = 0
}
