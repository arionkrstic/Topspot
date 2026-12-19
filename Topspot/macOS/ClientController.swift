import Combine
import Foundation
import Network
import PassthroughCore
import TopspotBluetooth
import TopspotCore
import TopspotNetwork
import TopspotSecurity

/// The Mac side of Topspot: Bluetooth control, pairing and data links, driven by
/// `SessionDriver`. Everything runs on the main queue; control traffic is small.
///
/// Applications reach the iPhone through `LocalProxy` on 127.0.0.1:17890, carried by the
/// inherited `Mux` over the active authenticated data link.
///
/// A transport change keeps the mux: the old link is detached, the iPhone sends its
/// stream positions as the first record of the new link, the Mac resumes with them and
/// answers with its own, and open streams continue (M1, D09).
///
/// Demand (D03, D13): while a session runs, a one-second main-queue timer reads the proxy's
/// cumulative byte counters and, while BLE data is open, the BLE flow controller's queue and
/// the sealed-byte backlog. `DemandMeter` turns them into samples for the driver's
/// `TransportCoordinator`, which may propose BLE ↔ peer Wi-Fi over BLE control in Auto.
/// Status, proposals, decisions and queue episodes go to the trace.
///
/// Status: not yet compiled on an Apple SDK.
final class ClientController: ObservableObject, ControlLinkAdapter, DataPathAdapter, WakeScheduler {
    @Published private(set) var status: SessionStatus = .stopped
    @Published private(set) var mode: DataMode = .auto
    @Published private(set) var pairedPhones: [PeerID] = []
    @Published var selectedPhone: PeerID?
    /// The iPhone this session was started with. The picker can change mid-session, so
    /// control and data events use this, never `selectedPhone`.
    private var sessionPhone: PeerID?
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingMessage: String?
    @Published private(set) var keepAwakeNote: String?
    @Published var keepAwakeEnabled = false { didSet { applyKeepAwake() } }
    @Published private(set) var traffic = TrafficSummary()
    private(set) var trace = TraceRecorder(origin: ProcessInfo.processInfo.systemUptime)
    private let keepAwake = KeepAwake()

    private let store: DeviceStore
    private let identity: DeviceIdentity
    private let central = ControlCentral(queue: .main)
    private let listener = PeerWiFiListener(queue: .main)
    private var driver: SessionDriver<SystemRandomSource>!
    private var secure: SecureControlInitiator?
    private var gatewayDevice: UUID?
    /// The peripheral whose control link last authenticated in this session (W2.3 selective
    /// rediscovery; only used when that debug variant is set).
    private var knownGateway: UUID?
    private var knownGatewayAttempt = 0
    private var dataLinks: [TransportKind: SecureConnection] = [:]
    private var bleData: SecureStreamSession?
    private var streams: [TransportKind: RecordByteStream] = [:]
    private var mux: Mux?
    private var muxTransport: TransportKind?
    private var awaitingResume: TransportKind?
    private let proxy = LocalProxy()
    /// usbmuxd attachment and the USB data path (U1.1). Attachment is reported to the
    /// machine but never selects USB; only the user's USB-only choice does.
    private let usb = USBLink()
    @Published private(set) var usbNote: String?
    private let muxQueue = DispatchQueue(label: "topspot.mux")
    private var pairing: (initiator: PairingInitiator, confirmation: PairingConfirmation?)?
    private var pairingMode = false

    // Demand sampling (main queue only).
    private static let sampleInterval: TimeInterval = 1
    /// Queued BLE data this old behind a credit stall means the iPhone is not reading:
    /// BLE is not a healthy place to move light traffic to.
    private static let bluetoothStallLimit: TimeInterval = 2
    /// While data stays queued, a queue entry is traced at most this often.
    private static let queueTraceInterval: TimeInterval = 10
    private var sampler: DispatchSourceTimer?
    private var sessionBaseline = LocalProxy.Counters()
    private var onlineSince: TimeInterval?
    private var lastQueueTraceAt: TimeInterval?

    init(store: DeviceStore = KeychainDeviceStore(service: (Bundle.main.bundleIdentifier ?? "topspot") + ".keys")) {
        self.store = store
        identity = (try? store.identity()) ?? DeviceIdentity()
        let peers = (try? store.pairedPeers()) ?? []
        pairedPhones = Array(peers).sorted { $0.raw < $1.raw }
        selectedPhone = pairedPhones.first
        driver = makeDriver(pairedPeers: peers)
        wireCentral()
        usb.onAttachmentChanged = { [weak self] attachment in
            guard let self else { return }
            self.usbNote = attachment.note
            self.driver.post(.usbAttachment(attachment.isAttached))
        }
        usb.start()
    }

    /// W2.3 recovery switches, from a debug-only setting (docs/RECOVERY.md). Release builds
    /// always run the control, which is today's behaviour.
    static let recovery: RecoverySettings = {
        #if DEBUG
        return RecoverySettings.fromDebugSetting(UserDefaults.standard.string(forKey: RecoverySettings.debugSettingKey))
        #else
        return .control
        #endif
    }()

    /// A driver whose events and demand samples go through `TransportCoordinator`.
    private func makeDriver(pairedPeers: Set<PeerID>) -> SessionDriver<SystemRandomSource> {
        var configuration = SessionConfiguration()
        configuration.recovery = Self.recovery  // heartbeat, BLE trigger and the trace label
        let machine: SessionMachine<SystemRandomSource> = SessionMachine(pairedPeers: pairedPeers,
                                                                          localTransports: [.bluetooth, .peerWiFi, .usb],
                                                                          configuration: configuration)
        let driver = SessionDriver(machine: machine, policy: TransportPolicy(), random: SystemRandomSource(),
                                   control: self, data: self, scheduler: self,
                                   clock: { ProcessInfo.processInfo.systemUptime })
        driver.onStatus = { [weak self] in self?.statusChanged($0) }
        driver.onTrace = { [weak self] event in
            self?.trace.record(event, now: ProcessInfo.processInfo.systemUptime)
        }
        return driver
    }

    // MARK: User actions

    func connect() {
        guard let phone = selectedPhone else { return }
        sessionPhone = phone
        driver.post(.userConnect(phone))
        startSampling()  // after the session starts; a refused connect stops it at once
    }

    func disconnect() {
        knownGateway = nil
        driver.post(.userDisconnect)
        stopSampling()
        retireMux()
        proxy.stop()
        keepAwake.release()
    }

    /// Text for a diagnostics export the user chooses to share. Contains no destinations,
    /// addresses or device identifiers.
    func exportTrace() -> String { trace.exportJSONLines() }

    private func statusChanged(_ newStatus: SessionStatus) {
        let now = ProcessInfo.processInfo.systemUptime
        status = newStatus
        trace.record(status: newStatus, now: now)
        if newStatus.hasInternet, sampler != nil, onlineSince == nil {
            onlineSince = now
            traffic.connectedFor = 0
        }
        applyKeepAwake()
    }

    // MARK: Demand sampling

    private func startSampling() {
        stopSampling()
        sessionBaseline = proxy.counters
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.sampleInterval, repeating: Self.sampleInterval,
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.sampleDemand() }
        sampler = timer
        timer.resume()
        sampleDemand()  // the demand meter's baseline
    }

    private func stopSampling() {
        sampler?.cancel()
        sampler = nil
        driver.resetDemand()
        onlineSince = nil
        lastQueueTraceAt = nil
        traffic = TrafficSummary()
    }

    /// One reading every interval. Offered bytes come from the proxy; the queue is what BLE
    /// has not yet sent (flow controller plus sealed backlog). Peer Wi-Fi's socket buffers are
    /// not visible here, so its queue reads as empty.
    private func sampleDemand() {
        guard sampler != nil else { return }
        guard driver.machine.isStarted else {
            stopSampling()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let counters = proxy.counters
        var queued = 0
        var oldest: TimeInterval = 0
        var bluetoothHealthy = driver.machine.controlUp
        if bleData != nil {
            let flow = central.flowMetrics
            queued = flow.queuedDataBytes + bluetoothBacklog.reduce(0) { $0 + $1.count }
            oldest = flow.oldestQueuedAge
            if flow.isCreditStalled && flow.oldestQueuedAge >= Self.bluetoothStallLimit { bluetoothHealthy = false }
        }

        if counters.bytesUp < sessionBaseline.bytesUp || counters.bytesDown < sessionBaseline.bytesDown {
            sessionBaseline = LocalProxy.Counters()  // the proxy's counters restarted
        }
        traffic.sessionBytesUp = counters.bytesUp - sessionBaseline.bytesUp
        traffic.sessionBytesDown = counters.bytesDown - sessionBaseline.bytesDown
        traffic.openConnections = counters.openConnections
        traffic.connectedFor = onlineSince.map { now - $0 }
        traffic.activeTransport = driver.machine.active

        let reading = DemandReading(time: now, bytesFromApps: counters.bytesUp, bytesForApps: counters.bytesDown,
                                    queuedBytes: queued, oldestQueuedAge: oldest)
        // The coordinator's meter merges fresh gateway reports (D18) and may send a BLE control
        // ping; the reading's time must use the driver's clock, since round trips span both.
        guard let measurement = driver.record(reading, bluetoothDataHealthy: bluetoothHealthy) else { return }
        traffic.uplinkBytesPerSecond = measurement.uplinkBytesPerSecond
        traffic.downlinkBytesPerSecond = measurement.downlinkBytesPerSecond
        traceQueue(measurement, now: now)
    }

    /// Queue episodes, not every sample: when data starts waiting, every
    /// `queueTraceInterval` while it waits, and once when it drains.
    private func traceQueue(_ measurement: DemandMeasurement, now: TimeInterval) {
        let bytes = measurement.sample.queuedBytes
        if bytes > 0 {
            if let last = lastQueueTraceAt, now - last < Self.queueTraceInterval { return }
            lastQueueTraceAt = now
            trace.record(.queue(bytes: bytes, oldestAge: measurement.oldestQueuedAge), now: now)
        } else if lastQueueTraceAt != nil {
            lastQueueTraceAt = nil
            trace.record(.queue(bytes: 0, oldestAge: 0), now: now)
        }
    }

    private func applyKeepAwake() {
        keepAwake.policy.optedIn = keepAwakeEnabled
        keepAwake.update(status: status)
        if case .blocked(let reason) = keepAwake.decision { keepAwakeNote = reason } else { keepAwakeNote = nil }
    }

    func select(_ newMode: DataMode) {
        mode = newMode
        driver.post(.userSelectMode(newMode))
    }

    /// Starts pairing with a nearby iPhone that has its pairing window open.
    func startPairing() {
        knownGateway = nil
        driver.post(.userDisconnect)
        stopSampling()
        pairingMode = true
        pairingMessage = "Open Topspot on your iPhone and tap Pair a Mac."
        central.startScanning()
    }

    func answerPairingCode(matches: Bool) {
        guard var current = pairing, var confirmation = current.confirmation else { return }
        let actions = confirmation.userAnswered(codesMatch: matches, now: ProcessInfo.processInfo.systemUptime)
        current.confirmation = confirmation
        pairing = current
        perform(actions)
    }

    func revoke(_ phone: PeerID) {
        try? store.revoke(phone)
        knownGateway = nil
        driver.post(.peerRevoked(phone))
        // A live session with the removed iPhone ends now, not at the next reconnect (gap 7).
        let remaining = ((try? store.pairedKeys()) ?? []).filter { DeviceIdentity.peerID(for: $0) != phone }
        if case .ended? = secure?.replaceAllowedKeys(remaining) {
            disconnect()
            disconnectControl()
        }
        pairedPhones.removeAll { $0 == phone }
        if selectedPhone == phone { selectedPhone = pairedPhones.first }
    }

    // MARK: Bluetooth

    private func wireCentral() {
        central.onAvailability = { [weak self] in self?.driver.post(.bluetoothChanged($0)) }
        central.onDiscovered = { [weak self] device in
            guard let self, self.gatewayDevice == nil else { return }
            // Identity is proven by Noise (or pairing), never by the advertisement.
            self.gatewayDevice = device
            self.central.stopScanning()
            self.central.connect(device)
        }
        central.onLinkReady = { [weak self] _ in
            guard let self else { return }
            if self.pairingMode {
                self.beginPairingExchange()
            } else if let phone = self.sessionPhone {
                self.driver.post(.controlConnected(phone))
            }
        }
        central.onLinkLost = { [weak self] _, _ in
            guard let self else { return }
            self.gatewayDevice = nil
            self.secure = nil
            let hadBluetoothData = self.bleData != nil
            if self.pairingMode { self.endPairing("The iPhone went out of range.") }
            self.driver.post(.controlLost)
            // BLE data rides the same connection, so it is gone too: close it and report it,
            // so the session does not treat BLE as active during the control-loss grace.
            if hadBluetoothData {
                self.closeData(.bluetooth)
                self.driver.post(.dataFailed(.bluetooth))
            }
        }
        central.onMessage = { [weak self] channel, bytes in self?.received(bytes, on: channel) }
        central.onProtocolError = { [weak self] _ in self?.central.disconnect() }
        central.onDataSpace = { [weak self] in self?.drainBluetooth() }
        // BLE credit grants travel sealed in the control session (B2.3). Not yet compiled.
        central.sealCredit = { [weak self] grant in self?.sealCreditGrant(grant) }
    }

    /// Seals a BLE credit grant in the control session (B2.3), or nil before it is established.
    /// Runs inside the central's write pump, so it touches only `secure`. Not yet compiled.
    private func sealCreditGrant(_ grant: Data) -> Data? {
        guard var link = secure, link.isEstablished, let sealed = try? link.seal(grant) else { return nil }
        secure = link
        return sealed
    }

    private func received(_ bytes: Data, on channel: BLEChannel) {
        if channel == .data {
            receivedBluetoothData(bytes)
            return
        }
        if PairingMessage.isPairing(bytes) {
            receivedPairing(bytes)
            return
        }
        guard var link = secure, let phone = sessionPhone else { return }
        let wasEstablished = link.isEstablished
        do {
            let plaintext = try link.receive(bytes)
            secure = link
            if !wasEstablished && link.isEstablished {
                knownGateway = gatewayDevice
                driver.post(.peerAuthenticated(phone))
            } else if let plaintext {
                // B2.3 (not yet compiled): sealed BLE credit grants go to the flow, and the
                // gateway's advert decides whether grants travel sealed or, for an older
                // gateway, in plaintext.
                if BLECreditGrant.isGrant(plaintext) { return central.receiveSealedCredit(plaintext) }
                if case .capabilities(let advert)? = try? ControlCodec.decode(plaintext) {
                    central.negotiateCredit(sealed: advert.features.contains(.sealedCredit))
                }
                driver.receiveControl(plaintext)
            }
        } catch {
            secure = nil
            driver.post(wasEstablished ? .controlLost : .peerAuthenticationFailed(phone))
            central.disconnect()
        }
    }

    // MARK: ControlLinkAdapter

    func connectControl(to peer: PeerID) {
        gatewayDevice = nil
        switch Self.recovery.controlConnectPlan(hasKnownGateway: knownGateway != nil) {
        case .scan:
            central.startScanning()
        case .reconnectKnown(let fallbackAfter):
            guard let known = knownGateway else { return central.startScanning() }
            gatewayDevice = known
            central.connect(known)
            knownGatewayAttempt &+= 1
            let attempt = knownGatewayAttempt
            DispatchQueue.main.asyncAfter(deadline: .now() + fallbackAfter) { [weak self] in
                guard let self, self.knownGatewayAttempt == attempt, self.driver.machine.controlConnecting else { return }
                // Not back in time: scan for the rest of the session, as the control does.
                self.knownGateway = nil
                self.central.disconnect()
                self.gatewayDevice = nil
                self.central.startScanning()
            }
        }
    }

    func authenticate(_ peer: PeerID) {
        guard let key = try? store.publicKey(for: peer),
              var link = try? SecureControlInitiator(identity: identity, peerPublicKey: key),
              let first = try? link.start() else {
            driver.post(.peerAuthenticationFailed(peer))
            return
        }
        secure = link
        _ = try? central.send(first, on: .control)
    }

    func disconnectControl() {
        secure = nil
        central.disconnect()
        gatewayDevice = nil
    }

    func sendControl(_ bytes: Data) -> Bool {
        guard var link = secure, let sealed = try? link.seal(bytes) else { return false }
        secure = link
        return (try? central.send(sealed, on: .control)) ?? false
    }

    // MARK: DataPathAdapter

    func openData(_ kind: TransportKind) {
        guard let sessionHash = secure?.sessionHash, let phone = sessionPhone,
              let key = try? store.publicKey(for: phone) else {
            driver.post(.dataFailed(kind))
            return
        }
        switch kind {
        case .peerWiFi:
            // The listener holds a few pending handshakes and hands over the first link whose
            // session-bound handshake completes on a peer-to-peer path (W1.2, docs/LINKS.md).
            listener.onBound = { [weak self] link in
                guard let self, self.dataLinks[.peerWiFi] == nil else { return link.cancel() }
                self.dataLinks[.peerWiFi] = link
                self.streams[.peerWiFi] = RecordByteStream(sendRecord: { [weak link] bytes in
                    DispatchQueue.main.async { link?.send(bytes) }
                    return link != nil
                }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
                link.onEvent = { [weak self] event in self?.dataEvent(event, kind: .peerWiFi) }
                self.dataEvent(.ready, kind: .peerWiFi)
            }
            listener.onAttemptFailed = { [weak self] _, observed in
                guard let self, let observed else { return }
                self.trace.record(.pathObserved(observed, for: .peerWiFi), now: ProcessInfo.processInfo.systemUptime)
            }
            listener.onFailure = { [weak self] _ in
                self?.listener.stop()
                self?.driver.post(.dataFailed(.peerWiFi))
            }
            let identity = self.identity
            do {
                try listener.start(sessionHash: sessionHash) {
                    try SecureStreamSession(initiator: identity, gatewayKey: key, sessionHash: sessionHash, transport: .peerWiFi)
                }
            } catch {
                driver.post(.dataFailed(.peerWiFi))
            }
        case .bluetooth:
            guard var session = try? SecureStreamSession(initiator: identity, gatewayKey: key,
                                                         sessionHash: sessionHash, transport: .bluetooth) else {
                driver.post(.dataFailed(.bluetooth))
                return
            }
            queueBluetooth(session.takeOutput())
            bleData = session
            streams[.bluetooth] = RecordByteStream(sendRecord: { [weak self] bytes in
                DispatchQueue.main.async { self?.sendBluetoothData(bytes) }
                return true
            }, closeLink: { [weak self] in DispatchQueue.main.async { self?.closeData(.bluetooth) } })
        case .usb:
            usb.open(sessionHash: sessionHash, identity: identity, gatewayKey: key,
                     onEvent: { [weak self] event in self?.dataEvent(event, kind: .usb) }) { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    self.usbNote = error.localizedDescription
                    self.driver.post(.dataFailed(.usb))
                case .success(let link):
                    self.dataLinks[.usb] = link
                    self.streams[.usb] = RecordByteStream(sendRecord: { [weak link] bytes in
                        DispatchQueue.main.async { link?.send(bytes) }
                        return link != nil
                    }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
                }
            }
        }
    }

    func closeData(_ kind: TransportKind) {
        switch kind {
        case .peerWiFi:
            listener.stop()
            dataLinks.removeValue(forKey: .peerWiFi)?.close()
        case .bluetooth:
            bleData = nil
            bluetoothBacklog.removeAll()
        case .usb:
            // Removing the link first means its `.closed` event does not report a failure.
            dataLinks.removeValue(forKey: .usb)?.close()
            usb.close()  // also abandons an open still waiting on usbmuxd
        }
        // Detaching the link suspends a resumable mux; it ends only by timeout or Stop.
        streams.removeValue(forKey: kind)?.terminate(DataLinkClosed())
        if muxTransport == kind { muxTransport = nil }
        if awaitingResume == kind { awaitingResume = nil }
    }

    /// Runs the mux on the newly ready link, after it is ready (make before break). An
    /// existing mux waits for the iPhone's positions and resumes; otherwise a new one starts.
    private func attachMux(to kind: TransportKind) {
        guard streams[kind] != nil, let sessionHash = secure?.sessionHash else { return }
        if let mux, !mux.isClosed {
            awaitingResume = kind
            return
        }
        let newMux = Mux(transport: streams[kind]!, isOpener: true, queue: muxQueue,
                         sessionID: MuxSession.id(for: sessionHash), resumable: true)
        newMux.onClose = { [weak self, weak newMux] _ in
            DispatchQueue.main.async { if let self, self.mux === newMux { self.retireMux() } }
        }
        newMux.start()
        mux = newMux
        muxTransport = kind
        proxy.mux = newMux
        try? proxy.start()
    }

    /// The first record of a link that continues the mux: the iPhone's stream positions.
    private func resume(_ kind: TransportKind, with record: Data) {
        awaitingResume = nil
        guard let mux, let stream = streams[kind], let positions = try? ResumeRecord.decode(record) else {
            retireMux()
            return
        }
        let link = dataLinks[kind]
        mux.resume(on: stream, peerStreams: positions.map(\.muxState)) { [weak self] mine in
            guard let reply = try? ResumeRecord.encode(mine.map(StreamPosition.init)) else { return }
            DispatchQueue.main.async {
                if kind == .bluetooth { self?.sendBluetoothData(reply) } else { link?.send(reply) }
            }
        }
        muxTransport = kind
    }

    private func retireMux() {
        mux?.close()
        mux = nil
        muxTransport = nil
        awaitingResume = nil
        proxy.mux = nil
    }

    private func sendBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            try session.send(bytes)
            bleData = session
            queueBluetooth(session.takeOutput())
        } catch {
            closeData(.bluetooth)
            driver.post(.dataFailed(.bluetooth))
        }
    }

    private func dataEvent(_ event: PeerWiFiLinkEvent, kind: TransportKind) {
        switch event {
        case .ready:
            driver.post(.dataReady(kind))
            if driver.machine.active == kind { attachMux(to: kind) }
        case .pathRejected, .closed:
            // The mux suspends and waits for the fallback link to resume it.
            streams.removeValue(forKey: kind)?.terminate(DataLinkClosed())
            if muxTransport == kind { muxTransport = nil }
            if awaitingResume == kind { awaitingResume = nil }
            if dataLinks.removeValue(forKey: kind) != nil { driver.post(.dataFailed(kind)) }
        case .data(let bytes):
            if awaitingResume == kind { resume(kind, with: bytes) } else { streams[kind]?.deliver(bytes) }
        }
    }

    private func receivedBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            let wasEstablished = session.isEstablished
            let records = try session.receive(bytes)
            let output = session.takeOutput()
            // Store the session first: a backlog overflow in queueBluetooth closes the BLE
            // path, and that close must not be undone by writing the old session back.
            bleData = session
            queueBluetooth(output)
            guard bleData != nil else { return }
            if !wasEstablished && session.isEstablished {
                driver.post(.dataReady(.bluetooth))
                if driver.machine.active == .bluetooth { attachMux(to: .bluetooth) }
            }
            for record in records {
                if awaitingResume == .bluetooth { resume(.bluetooth, with: record) } else { streams[.bluetooth]?.deliver(record) }
            }
        } catch {
            bleData = nil
            driver.post(.dataFailed(.bluetooth))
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
            closeData(.bluetooth)
            driver.post(.dataFailed(.bluetooth))
            return
        }
        drainBluetooth()
    }

    private func drainBluetooth() {
        while let next = bluetoothBacklog.first {
            guard (try? central.send(next, on: .data)) == true else { return }
            bluetoothBacklog.removeFirst()
        }
    }

    // MARK: WakeScheduler

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        let delay = max(0, time - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: fire)
    }

    // MARK: Pairing

    private func beginPairingExchange() {
        var initiator = PairingInitiator(localStatic: identity.privateKey)
        guard let commitment = try? initiator.commit() else { return endPairing("Pairing could not start.") }
        pairing = (initiator, nil)
        _ = try? central.send(PairingMessage.commit(commitment).encoded(), on: .control)
    }

    private func receivedPairing(_ bytes: Data) {
        guard pairingMode, var current = pairing, let message = try? PairingMessage(decoding: bytes) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch message {
        case .offer(let offer):
            guard current.confirmation == nil, let result = try? current.initiator.reveal(after: offer) else {
                return endPairing("Pairing failed.")
            }
            let (reveal, outcome) = result
            current.confirmation = PairingConfirmation(outcome: outcome, now: now)
            pairing = current
            pairingCode = outcome.code
            pairingMessage = "Check that your iPhone shows the same code."
            _ = try? central.send(PairingMessage.reveal(reveal).encoded(), on: .control)
        case .confirm(let tag):
            guard var confirmation = current.confirmation else { return }
            let actions = confirmation.receivedPeerConfirmation(tag, now: now)
            current.confirmation = confirmation
            pairing = current
            perform(actions)
        case .abort:
            endPairing("Pairing was cancelled on the iPhone.")
        case .commit, .reveal:
            endPairing("Pairing failed.")
        }
    }

    private func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .sendConfirmation(let tag):
                _ = try? central.send(PairingMessage.confirm(tag).encoded(), on: .control)
            case .store(let remoteStatic):
                try? store.addPaired(publicKey: remoteStatic)
                let peer = DeviceIdentity.peerID(for: remoteStatic)
                if !pairedPhones.contains(peer) { pairedPhones.append(peer) }
                selectedPhone = peer
                driver = makeDriver(pairedPeers: Set(pairedPhones))
                // A new machine starts with no cable; tell it what usbmuxd reports.
                driver.post(.usbAttachment(usb.attachment.isAttached))
                endPairing("Paired.")
            case .abort:
                _ = try? central.send(PairingMessage.abort.encoded(), on: .control)
                endPairing("Pairing failed. Nothing was saved.")
            }
        }
    }

    private func endPairing(_ message: String) {
        pairingMode = false
        pairing = nil
        pairingCode = nil
        pairingMessage = message
        central.disconnect()
        gatewayDevice = nil
    }
}

/// What the menu shows about traffic. Rates are offered demand per direction over the last
/// sample window; session bytes count from Connect; duration from the first moment the
/// session had Internet.
struct TrafficSummary: Equatable {
    var uplinkBytesPerSecond: Double = 0
    var downlinkBytesPerSecond: Double = 0
    var sessionBytesUp: UInt64 = 0
    var sessionBytesDown: UInt64 = 0
    var openConnections = 0
    var connectedFor: TimeInterval?
    var activeTransport: TransportKind?
}
