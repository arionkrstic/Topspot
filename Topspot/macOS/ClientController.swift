import Combine
import Foundation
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
/// Demand (D03, D13): while a session runs, a main-queue timer (1 s, 4 s while idle) reads the
/// proxy's cumulative byte counters and, while BLE data is open, the BLE flow controller's queue and
/// the sealed-byte backlog. `DemandMeter` turns them into samples for the driver's
/// `TransportCoordinator`, which may propose BLE ↔ peer Wi-Fi over BLE control in Auto.
/// Status, proposals, decisions and queue episodes go to the trace.
///
/// Status: not yet compiled on an Apple SDK.
final class ClientController: ObservableObject, ControlLinkAdapter, DataPathAdapter, WakeScheduler {
    @Published private(set) var status: SessionStatus = .stopped
    @Published private(set) var mode: DataMode = .auto
    @Published private(set) var pairedPhones: [PeerID] = []
    // Failed durable removals stay visible for an explicit retry, never as usable phones.
    @Published private(set) var pendingRemovals: Set<PeerID> = []
    var availablePhones: [PeerID] { pairedPhones.filter { !pendingRemovals.contains($0) } }
    @Published var selectedPhone: PeerID?
    /// The iPhone this session was started with. The picker can change mid-session, so
    /// control and data events use this, never `selectedPhone`.
    private var sessionPhone: PeerID?
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingMessage: String?
    @Published private(set) var keepAwakeNote: String?
    @Published var keepAwakeEnabled = false { didSet { applyKeepAwake() } }
    /// P2.5: observed only by the menu's traffic rows, so a sample never re-renders the menu
    /// bar label or the rest of the menu, and is published only when a figure changed.
    let traffic = LiveValue(TrafficSummary())
    private var trace = TraceRecorder(origin: ProcessInfo.processInfo.systemUptime)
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
    /// N1.5 discovery: peripherals whose control link failed authentication in this session,
    /// oldest first. Skipped on rediscovery so a stranger's Topspot iPhone nearby cannot keep
    /// the Mac from finding the user's own. Bounded; cleared on Connect, Disconnect and pairing.
    /// Never traced or stored: the identifier is CoreBluetooth's local handle and proves nothing.
    private var deniedPeripherals: [UUID] = []
    private static let deniedPeripheralLimit = 8
    /// N1.5 discovery: the peripheral that last authenticated as each paired iPhone, in memory
    /// for this launch only. Preferred when seen; identity is still proven only by Noise.
    private var lastAuthenticated: [PeerID: UUID] = [:]
    /// Another Topspot peripheral seen while the preferred one may still appear.
    private var heldPeripheral: UUID?
    private var discoveryGeneration = 0
    /// How long a scan waits for the preferred peripheral before trying another one.
    private static let preferredPeripheralWait: TimeInterval = 2
    /// N1.5 listener reuse (docs/RECOVERY.md edit 4): the control session hash the running
    /// peer Wi-Fi listener was started for; nil when it is stopped.
    private var listenerSession: Data?
    private var dataLinks: [TransportKind: SecureConnection] = [:]
    /// The BLE data session and its sealed backlog (docs/BLE-DATA-CHANNEL.md).
    private var bleData: BluetoothDataChannel?
    private var streams: [TransportKind: RecordByteStream] = [:]
    private var mux: Mux?
    private var muxAttachment = MacRelayAttachment()
    private var muxTransport: TransportKind? { muxAttachment.attached }
    private var awaitingResume: TransportKind?
    private let proxy = LocalProxy()
    // No automatic public resolver. Only a future caller with explicit per-provider
    // disclosure, public zones and a live, complete scoped resolver snapshot may opt in.
    private var optInRelayDNS: RelayDNSOverHTTPS?
    @MainActor
    func makeOptInRelayDNS(consentedEndpoint: RelayDNSOverHTTPS.Endpoint, policy: RelayDNSPolicy,
                           scopeIsCurrent: @escaping @MainActor () -> Bool) throws -> RelayDNSOverHTTPS {
        retireOptInRelayDNS()
        guard scopeIsCurrent(), let peer = sessionPhone, let sessionHash = secure?.sessionHash,
              case .online = status, relayIsUsable, let owner = mux else { throw RelayDNSOverHTTPS.Failure.missingLease }
        let id = UUID()
        let client = try RelayDNSOverHTTPS(consentedEndpoint: consentedEndpoint, policy: policy,
            authenticatedSession: id, ownedLoopbackPort: LocalProxy.defaultPort) { [weak self, weak owner] key, port in
                guard let self, let owner, key == id, port == LocalProxy.defaultPort,
                      scopeIsCurrent(), self.sessionPhone == peer, self.secure?.sessionHash == sessionHash,
                      self.driver.machine.peerMessagesAccepted, case .online = self.status,
                      self.relayIsUsable, self.mux === owner else { return false }
                return true
            }
        optInRelayDNS = client
        return client
    }

    /// All production callbacks on this controller run on the main queue. The policy
    /// owner must also revoke on any resolver-scope change, before authorizing new queries.
    func retireOptInRelayDNS() {
        guard let client = optInRelayDNS else { return }
        MainActor.assumeIsolated { client.invalidate() }
        optInRelayDNS = nil
    }
    @Published private(set) var proxyAvailability: LoopbackProxyListener.Availability = .stopped
    /// A negotiated data path isn't useful to apps until the loopback listener is ready.
    let routing = RouteTrial()
    @Published private(set) var menuRelayReady = false
    var proxyIsUsable: Bool { relayIsUsable }

    /// usbmuxd attachment and the USB data path (U1.1). Attachment is reported to the
    /// machine but never selects USB; only the user's USB-only choice does.
    private let usb = USBLink()
    @Published private(set) var usbNote: String?
    private let muxQueue = DispatchQueue(label: "topspot.mux")
    private var confirmingPhone: PeerID?
    private var pairing: (initiator: PairingInitiator, confirmation: PairingConfirmation?)?
    /// True from Pair an iPhone… until the pairing ends, times out or is cancelled. Published so
    /// the menu can offer Cancel (R1).
    @Published private(set) var pairingMode = false
    /// R1: bumped when pairing starts or ends, and for each new deadline, so a timer scheduled
    /// for one pairing never ends a later one.
    private var pairingGeneration = 0
    private var pairingDeadlineToken = 0
    /// R1: the code confirmation's deadline, as on the iPhone (`GatewayController.pairingTimeout`).
    private static let pairingTimeout: TimeInterval = 120
    /// R2: peripherals that refused this pairing's commit before any offer (no pairing window
    /// open, such as the user's own serving iPhone), with when they may be tried again. Bounded
    /// by the pairing's own deadline; cleared when pairing starts.
    private var pairingRefusals: [UUID: TimeInterval] = [:]
    private static let pairingRetryAfter: TimeInterval = 10
    /// R3: `goodbye` was just queued, so the next `disconnectControl()` lets it reach the radio.
    private var goodbyeQueued = false
    /// R3: the longest Disconnect keeps the BLE link up for a queued goodbye or pairing message.
    private static let controlFlushLimit: TimeInterval = 1
    /// R5: how long a suspended mux waits on a new link for the iPhone's stream positions before
    /// it is replaced by a new one. A hypothesis to calibrate on devices.
    private static let resumeWait: TimeInterval = 10
    private var resumeWaitGeneration = 0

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
    private var bleFlowGate = BLEFlowTraceGate.recommended
    /// The machine's one wake timer (P2.2, D26).
    private let wake = WakeTimer()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // Only construct a controller after persistent state has loaded. The stored property
    // initializers above create real adapters, so a failure inside init would be too late.
    init(store: DeviceStore, startup: MacStartupIdentity) {
        self.store = store
        self.identity = startup.identity
        let peers = startup.peers
        pairedPhones = Array(peers).sorted { $0.raw < $1.raw }
        selectedPhone = pairedPhones.first
        driver = makeDriver(pairedPeers: peers)
        proxy.endpoint.onAvailability = { [weak self] value in
            self?.proxyAvailability = value
            self?.updateRoutingReadiness()
            self?.applyKeepAwake()
        }
        wireCentral()
        keepAwake.onConditionsChanged = { [weak self] in self?.applyKeepAwake() }
        usb.onAttachmentChanged = { [weak self] attachment in
            guard let self else { return }
            self.assignIfChanged(\.usbNote, attachment.note)
            self.driver.post(.usbAttachment(attachment.isAttached))
        }
        usb.start()
    }

    /// W2.3 recovery switches (`RecoverySettings.forThisBuild`): the control in release builds.
    static let recovery = RecoverySettings.forThisBuild

    /// A driver whose events and demand samples go through `TransportCoordinator`.
    private func makeDriver(pairedPeers: Set<PeerID>) -> SessionDriver<SystemRandomSource> {
        var configuration = SessionConfiguration()
        configuration.recovery = Self.recovery  // heartbeat, BLE trigger and the trace label
        let machine = SessionMachine<SystemRandomSource>(pairedPeers: pairedPeers.subtracting(pendingRemovals), localTransports: [.bluetooth, .peerWiFi, .usb],
                                                         mode: mode, configuration: configuration)
        let driver = SessionDriver(machine: machine, random: SystemRandomSource(), control: self, data: self, scheduler: self,
                                   clock: { ProcessInfo.processInfo.systemUptime })
        driver.onStatus = { [weak self] in self?.statusChanged($0) }
        driver.onTrace = { [weak self] event in
            guard let self else { return }
            self.record(event)
            // D1.6: a peripheral that connected but did not authenticate in time is skipped on
            // rediscovery, like one that failed the handshake. Traced before the machine's
            // effects run, so `gatewayDevice` is still the link it gave up on; `deny` never
            // denies the peripheral that last authenticated as this iPhone.
            if event == .controlTimeout(.authentication), !self.pairingMode, let device = self.gatewayDevice {
                self.deny(device)
            }
        }
        return driver
    }

    // MARK: User actions

    func connect() {
        guard let phone = selectedPhone, availablePhones.contains(phone) else { return }
        // R1: Connect during pairing ends the pairing first, so the next link starts control,
        // not a pairing exchange.
        cancelPairing()
        if phone != sessionPhone {
            // R9: the previous iPhone's peripheral is not this one's (selective rediscovery).
            knownGateway = nil
            // R5: the other iPhone never held this mux, so it would send no positions to resume.
            retireMux()
        }
        sessionPhone = phone
        clearDiscoveryMemory()
        routing.connect()
        driver.post(.userConnect(phone))
        updateRoutingReadiness()
        startSampling()  // after the session starts; a refused connect stops it at once
    }

    func retryLocalProxy() {
        guard status.hasInternet, let mux, !mux.isClosed else { return }
        proxy.endpoint.start(retrying: true)
    }

    func disconnect() {
        endSession()
        retireMux()
        keepAwake.release()
    }

    /// What Disconnect and Pair share: the session and its sampling end, discovery starts over.
    private func endSession() {
        retireOptInRelayDNS()
        routing.stop()
        knownGateway = nil
        clearDiscoveryMemory()
        driver.post(.userDisconnect)
        stopSampling()
    }

    /// Text for a diagnostics export the user chooses to share. Contains no destinations,
    /// addresses or device identifiers.
    func exportTrace() -> String { routing.timeline.merging(session: trace) }

    private func statusChanged(_ newStatus: SessionStatus) {
        let now = self.now
        status = newStatus
        updateRoutingReadiness()
        trace.record(status: newStatus, now: now)
        if newStatus.hasInternet, sampler != nil, onlineSince == nil {
            onlineSince = now
            traffic.update { $0.connectedFor = 0 }
        }
        applyKeepAwake()
    }

    /// Main queue only. A status label or an open TCP port alone is insufficient:
    /// require the selected session, a current authenticated link and its attached mux.
    private var relayIsUsable: Bool {
        let dataReady = mux.map { proxy.mux === $0 && !$0.isClosed && !$0.isSuspended } ?? false
        return MacRelayEvidence.usable(session: status, attached: muxTransport,
                                       listenerReady: proxyAvailability == .ready,
                                       muxReady: dataReady && awaitingResume == nil)
    }

    private func updateRoutingReadiness() {
        let ready = relayIsUsable
        if ready != menuRelayReady { menuRelayReady = ready }
        let value: NativeRelayState
        switch status {
        case .online:
            if proxyAvailability.canRetry { value = .listenerFailed }
            else if ready { value = .ready }
            else if proxyAvailability == .ready, let mux, !mux.isClosed,
                    awaitingResume != nil || muxAttachment.isPending ||
                    driver.machine.candidate != nil { value = .switchingPath }
            else { value = .preparingListener }
        case .controlConnected, .establishingData: value = .awaitingData
        case .stopped, .connectingControl, .authenticating: value = .awaitingControl
        case .bluetoothUnavailable, .permissionDenied, .authenticationRequired, .offline, .controlRecovering: value = .unavailable
        }
        if value != .ready { retireOptInRelayDNS() }
        routing.update(value)
    }

    // MARK: Demand sampling

    private func startSampling() {
        stopSampling()
        sessionBaseline = proxy.counters
        bleFlowGate.reset()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // One-shot: each reading schedules the next at the driver's recommended interval (P2.2).
        timer.schedule(deadline: .now() + Self.sampleInterval, leeway: .milliseconds(100))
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
        traffic.set(TrafficSummary())
    }

    /// P2.2: the next reading comes when the driver says it may (1 s, 4 s while idle, 30 s while the
    /// session waits for Connect, R4). Leeway: 100 ms (10 %) at 1 s, the least the system needs to
    /// coalesce the wakeup (P2.5); 250 ms at 4 s, inside the meter's 5 s gap rule; 3 s at 30 s, a
    /// reading that starts a new baseline anyway, as on the iPhone with no client.
    private func scheduleNextSample() {
        guard let sampler else { return }
        let interval = driver.recommendedSampleInterval
        let leeway = interval >= DemandMeterConfiguration.unattendedInterval ? 3000 : (interval > Self.sampleInterval ? 250 : 100)
        sampler.schedule(deadline: .now() + interval, leeway: .milliseconds(leeway))
    }

    /// One reading every interval. Offered bytes come from the proxy; the queue is what BLE
    /// has not yet sent (flow controller plus sealed backlog). Peer Wi-Fi's socket buffers are
    /// not visible here, so its queue reads as empty.
    private func sampleDemand() {
        guard sampler != nil else { return }
        guard driver.machine.isStarted else { return stopSampling() }
        updateRoutingReadiness()
        defer { scheduleNextSample() }
        let now = self.now
        // T1.4: cumulative BLE flow counters, only when they changed (BLEFlowTraceGate). One
        // read of the flow serves the trace and the queue below.
        let flow = central.flowMetrics
        let flowSample = BLEFlowSample(flow)
        if bleFlowGate.shouldRecord(flowSample, now: now) { trace.record(.bleFlow(flowSample), now: now) }
        let counters = proxy.counters
        var queued = 0
        var oldest: TimeInterval = 0
        var bluetoothHealthy = driver.machine.controlUp
        if let bleData {
            queued = flow.queuedDataBytes + bleData.backlogBytes
            oldest = flow.oldestQueuedAge
            if flow.isCreditStalled && flow.oldestQueuedAge >= Self.bluetoothStallLimit { bluetoothHealthy = false }
        }

        if counters.bytesUp < sessionBaseline.bytesUp || counters.bytesDown < sessionBaseline.bytesDown {
            sessionBaseline = LocalProxy.Counters()  // the proxy's counters restarted
        }
        let reading = DemandReading(time: now, bytesFromApps: counters.bytesUp, bytesForApps: counters.bytesDown,
                                    queuedBytes: queued, oldestQueuedAge: oldest)
        // The coordinator's meter merges fresh gateway reports (D18) and may send a BLE control
        // ping; the reading's time must use the driver's clock, since round trips span both.
        let measurement = driver.record(reading, bluetoothDataHealthy: bluetoothHealthy)
        // P2.5: the menu's figures are built in a copy and published once, if any changed.
        var shown = traffic.value
        shown.sessionBytesUp = counters.bytesUp - sessionBaseline.bytesUp
        shown.sessionBytesDown = counters.bytesDown - sessionBaseline.bytesDown
        shown.openConnections = counters.openConnections
        shown.connectedFor = onlineSince.map { now - $0 }
        shown.activeTransport = driver.machine.active
        let latest = driver.coordinator.meter.latestMeasurement
        shown.uplinkBytesPerSecond = latest?.uplinkBytesPerSecond
        shown.downlinkBytesPerSecond = latest?.downlinkBytesPerSecond
        if let measurement { traceQueue(measurement, now: now) }
        traffic.set(shown)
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
        keepAwake.update(status: status.hasInternet && !proxyIsUsable ? .stopped : status)
        var note: String?
        if case .blocked(let reason) = keepAwake.decision { note = reason }
        assignIfChanged(\.keepAwakeNote, note)
    }

    func select(_ newMode: DataMode) {
        mode = newMode
        // R8: a USB open failure reason belongs to USB only; other modes show only what the
        // cable itself reports.
        if newMode != .usbOnly { assignIfChanged(\.usbNote, usb.attachment.note) }
        driver.post(.userSelectMode(newMode))
    }

    /// Starts pairing with a nearby iPhone that has its pairing window open.
    func startPairing() {
        cancelPairing()  // Pair another… pressed again starts over
        endSession()
        // R5: the session ended with a goodbye, so the iPhone ended its mux too.
        retireMux()
        pairingMode = true
        pairingGeneration &+= 1
        pairingRefusals = [:]
        pairingMessage = "Open Topspot on your iPhone and tap Pair a Mac."
        // R1: the scan lasts no longer than an iPhone's pairing window.
        armPairingDeadline(after: PairingWindow().windowLength)
        central.startScanning()
    }

    /// Ends pairing on the user's word (the menu's Cancel, or Connect). An iPhone already in
    /// the exchange is told, so its screen closes too.
    func cancelPairing() {
        guard pairingMode else { return }
        if pairing != nil { sendPairing(.abort) }
        endPairing(nil)
    }

    func answerPairingCode(matches: Bool) {
        confirm { $0.userAnswered(codesMatch: matches, now: now) }
    }

    /// The user confirmed Remove. End local access before touching storage, even if the
    /// Keychain is locked. Only its successful deletion is durable across process restarts.
    func revoke(_ phone: PeerID) {
        guard pairedPhones.contains(phone) else { return }
        pendingRemovals.insert(phone)
        lastAuthenticated[phone] = nil
        if confirmingPhone == phone { cancelPairing() }
        // A single control initiator belongs to exactly one phone. Removing an unrelated
        // phone must not tear down a working link, even if its Keychain read would fail.
        let ownsControl = secure?.peer == phone
        if ownsControl { _ = secure?.replaceAllowedKeys([]) }
        if ownsControl || driver.machine.target == phone || (!pairingMode && sessionPhone == phone) {
            disconnect()  // includes active data, mux, proxy, sampler and sleep assertion
            disconnectControl()
        }
        driver.post(.peerRevoked(phone))
        if sessionPhone == phone { sessionPhone = nil }
        if selectedPhone == phone { selectedPhone = availablePhones.first }
        // Leave its retry row and process-local block intact when persistence fails.
        guard (try? store.revoke(phone)) != nil else { return }
        pairedPhones.removeAll { $0 == phone }
        pendingRemovals.remove(phone)
        record(.lifecycle("pairingRevoked"))
    }

    // MARK: Bluetooth

    private func wireCentral() {
        central.onAvailability = { [weak self] in self?.driver.post(.bluetoothChanged($0)) }
        central.onDiscovered = { [weak self] device in self?.discovered(device) }
        central.onLinkReady = { [weak self] _ in
            guard let self else { return }
            if self.pairingMode {
                self.beginPairingExchange()
            } else if let phone = self.sessionPhone {
                self.driver.post(.controlConnected(phone))
            }
        }
        central.onLinkLost = { [weak self] device, error in
            guard let self else { return }
            // N1.5: a gateway that withdrew its service before the Noise handshake finished
            // refused this Mac (a stranger's iPhone answers an unknown Mac this way).
            if !self.pairingMode, (error as? ControlServiceInvalidated) != nil,
               let link = self.secure, !link.isEstablished {
                self.deny(device)
            }
            self.gatewayDevice = nil
            self.secure = nil
            // RECOVERY.md edit 4: a kept listener ends with its control session (gated).
            if Self.recovery.recreateListenerOnConfirmedFailure { self.stopListener() }
            let hadBluetoothData = self.bleData != nil
            if self.pairingMode { self.endPairing("The iPhone went out of range.") }
            self.driver.post(.controlLost)
            // BLE data rides the same connection, so it is gone too: close it and report it,
            // so the session does not treat BLE as active during the control-loss grace.
            if hadBluetoothData { self.failBluetoothData() }
        }
        central.onMessage = { [weak self] channel, bytes in self?.received(bytes, on: channel) }
        central.onProtocolError = { [weak self] _ in self?.controlProtocolFailed() }
        central.onDataSpace = { [weak self] in self?.bleData?.drain() }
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
        if channel == .data { return receivedBluetoothData(bytes) }
        if PairingMessage.isPairing(bytes) { return receivedPairing(bytes) }
        guard var link = secure, let phone = sessionPhone else { return }
        let wasEstablished = link.isEstablished
        do {
            let plaintext = try link.receive(bytes)
            secure = link
            if !wasEstablished && link.isEstablished {
                knownGateway = gatewayDevice
                if let device = gatewayDevice {
                    lastAuthenticated[phone] = device
                    deniedPeripherals.removeAll { $0 == device }
                }
                driver.post(.peerAuthenticated(phone))
            } else if let plaintext {
                // B2.3 (not yet compiled): sealed BLE credit grants go to the flow, and the
                // gateway's advert decides whether grants travel sealed or, for an older
                // gateway, in plaintext.
                if BLECreditGrant.isGrant(plaintext) { return central.receiveSealedCredit(plaintext) }
                switch try? ControlCodec.decode(plaintext) {
                case .capabilities(let advert)?:
                    central.negotiateCredit(sealed: advert.features.contains(.sealedCredit))
                    record(.creditMode(central.creditMode))
                case .goodbye?:
                    // R5: the iPhone ended this client (Stop, or another Mac), and with it its mux,
                    // so a later link must start a new mux, not wait for positions.
                    retireMux()
                case .modeDecision(let decision)?:
                    // B2.4: the gateway's acceptance of a BLE proposal marks its data boundary
                    // (it cut its unsent BLE data before queuing it), so any partly received or
                    // unread BLE data of the abandoned session is dropped before a later
                    // fragment is read.
                    if decision.accepted, let pending = driver.machine.pendingProposal,
                       pending.id == decision.proposalID, pending.transport == .bluetooth {
                        central.discardInboundData()
                    }
                default:
                    break
                }
                driver.receiveControl(plaintext)
            }
        } catch {
            secure = nil
            if !wasEstablished, let device = gatewayDevice, device != lastAuthenticated[phone] {
                // N1.5: a peripheral never proven to be this iPhone failed the handshake. It may
                // be someone else's Topspot iPhone, so skip it and look again within the
                // session's bounded recovery instead of ending the session.
                deny(device)
                return loseControl()
            }
            // `central.disconnect()` is quiet (B2.4), so an established session's failure is
            // reported here, with its BLE data, as any other control protocol failure.
            if wasEstablished { return controlProtocolFailed() }
            driver.post(.peerAuthenticationFailed(phone))
            central.disconnect()
        }
    }

    /// The BLE flow failed (framing, credit or envelope), or a sealed credit grant could not be
    /// queued after it spent a control-session nonce (D21). Either way the two ends are out of
    /// step, so control is lost now (N1.5): no further message is sealed on this session, and
    /// the machine hears of the loss without waiting for CoreBluetooth's disconnect callback.
    ///
    /// `central.disconnect()` is quiet (B2.4): the link it ends never reports `onLinkLost`, so
    /// every path here posts `.controlLost` itself, exactly once: in pairing after ending the
    /// pairing, otherwise after `disconnectControl()` (with or without a session yet).
    private func controlProtocolFailed() {
        let hadBluetoothData = bleData != nil
        if pairingMode { endPairing("Pairing failed.", flush: false) } else { disconnectControl() }
        driver.post(.controlLost)
        if hadBluetoothData { failBluetoothData() }
    }

    /// Ends the control link and reports the loss, which the quiet disconnect does not (B2.4).
    private func loseControl() {
        disconnectControl()
        driver.post(.controlLost)
    }

    // MARK: Discovery (N1.5)

    /// A peripheral advertising the Topspot service. Identity is proven by Noise (or pairing),
    /// never by the advertisement: this only chooses which peripheral to try first.
    private func discovered(_ device: UUID) {
        // A discovery already queued when a scan stopped must not reconnect an idle Mac.
        guard gatewayDevice == nil, pairingMode || driver.machine.controlConnecting else { return }
        if pairingMode {
            // R2: an iPhone that just refused this pairing is skipped for a while.
            if let until = pairingRefusals[device], now < until { return }
            return connectGateway(device)
        }
        guard !deniedPeripherals.contains(device) else { return }
        let preferred = sessionPhone.flatMap { lastAuthenticated[$0] }
        if preferred == nil || device == preferred { return connectGateway(device) }
        // Another Topspot peripheral: wait briefly for the one that last authenticated as this
        // iPhone, then try this one if it has not appeared.
        guard heldPeripheral == nil else { return }
        heldPeripheral = device
        let generation = discoveryGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.preferredPeripheralWait) { [weak self] in
            guard let self, self.discoveryGeneration == generation, self.gatewayDevice == nil,
                  !self.pairingMode, self.driver.machine.controlConnecting,
                  let held = self.heldPeripheral else { return }
            self.connectGateway(held)
        }
    }

    private func connectGateway(_ device: UUID) {
        cancelHeldPeripheral()
        gatewayDevice = device
        central.stopScanning()
        central.connect(device)
    }

    /// Forgets a peripheral held while waiting for the preferred one, and its timer.
    private func cancelHeldPeripheral() {
        heldPeripheral = nil
        discoveryGeneration &+= 1
    }

    /// Remembers that `device` failed authentication in this session. The peripheral that last
    /// authenticated as this session's iPhone is never denied, so a radio fault cannot lock the
    /// user's own iPhone out until the next Connect.
    private func deny(_ device: UUID) {
        if let phone = sessionPhone, lastAuthenticated[phone] == device { return }
        guard !deniedPeripherals.contains(device) else { return }
        deniedPeripherals.append(device)
        if deniedPeripherals.count > Self.deniedPeripheralLimit { deniedPeripherals.removeFirst() }
    }

    private func clearDiscoveryMemory() {
        deniedPeripherals.removeAll()
        cancelHeldPeripheral()
    }

    // MARK: ControlLinkAdapter

    func connectControl(to peer: PeerID) {
        goodbyeQueued = false
        gatewayDevice = nil
        cancelHeldPeripheral()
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
        guard !pendingRemovals.contains(peer), let key = try? store.publicKey(for: peer),
              var link = try? SecureControlInitiator(identity: identity, peerPublicKey: key),
              let first = try? link.start() else { return driver.post(.peerAuthenticationFailed(peer)) }
        secure = link
        // N1.5: a handshake message that cannot be queued would leave the handshake waiting
        // with nothing sent, so treat it as control loss now; recovery stays bounded.
        if (try? central.send(first, on: .control)) != true { loseControl() }
    }

    func disconnectControl() {
        secure = nil
        // R3: after a goodbye, let it reach the radio before the link ends (bounded).
        if goodbyeQueued {
            goodbyeQueued = false
            central.disconnect(flushingControlWithin: Self.controlFlushLimit)
        } else {
            central.disconnect()
        }
        gatewayDevice = nil
        cancelHeldPeripheral()
        // RECOVERY.md edit 4: a kept listener ends with its control session (gated).
        if Self.recovery.recreateListenerOnConfirmedFailure { stopListener() }
    }

    /// Seals and queues one control message through `ControlCentral.sendSealedControl` (B2.4),
    /// which checks control queue room before sealing, so a full queue spends no Noise nonce:
    /// it returns false, and the driver treats the refused send as control loss as before. A
    /// thrown error means the message could never fit or was sealed and then not queued: a nonce
    /// may be spent, so the next sealed message would not open on the iPhone. The session is
    /// dropped here, before returning, so nothing else (a credit grant included) is sealed on it;
    /// the driver then disconnects and posts the loss.
    ///
    /// A BLE proposal marks the data boundary: BLE data still open is closed and this end's
    /// unsent BLE data is cut just before the proposal is queued, so the gateway, which discards
    /// its inbound BLE data when it reads the proposal, never sees a later fragment of the
    /// abandoned session (B2.4).
    func sendControl(_ bytes: Data) -> Bool {
        guard secure != nil else { return false }
        let message = try? ControlCodec.decode(bytes)
        if case .proposeMode(let proposal)? = message, proposal.transport == .bluetooth {
            if bleData != nil || streams[.bluetooth] != nil { closeData(.bluetooth) }
            central.cutPendingData()
        }
        do {
            let queued = try central.sendSealedControl(plaintextLength: bytes.count) {
                guard var link = self.secure else { return nil }
                let sealed = try link.seal(bytes)
                // Stored before returning: after queuing, the central's pump may seal a credit
                // grant on this session, and it must see the nonce this message used.
                self.secure = link
                return sealed
            }
            if queued, case .goodbye? = message { goodbyeQueued = true }
            return queued
        } catch {
            secure = nil
            return false
        }
    }

    // MARK: DataPathAdapter

    func openData(_ kind: TransportKind) {
        guard let sessionHash = secure?.sessionHash, let phone = sessionPhone, !pendingRemovals.contains(phone),
              let key = try? store.publicKey(for: phone) else { return driver.post(.dataFailed(kind)) }
        switch kind {
        case .peerWiFi:
            // The listener holds a few pending handshakes and hands over the first link whose
            // session-bound handshake completes on a peer-to-peer path (W1.2, docs/LINKS.md).
            listener.onBound = { [weak self] link in
                // With listener reuse a kept listener may bind after its open was closed, so a
                // link is adopted only while the machine's candidate is peer Wi-Fi (edit 4).
                guard let self, self.dataLinks[.peerWiFi] == nil,
                      !Self.recovery.recreateListenerOnConfirmedFailure || self.driver.machine.candidate == .peerWiFi
                else { return link.cancel() }
                self.dataLinks[.peerWiFi] = link
                // T1.4: the path class the link was accepted on, before it is reported ready.
                if let path = link.acceptedPath { self.record(.pathAccepted(path, for: .peerWiFi)) }
                self.streams[.peerWiFi] = RecordByteStream(link: link)
                link.onEvent = { [weak self] event in self?.dataEvent(event, kind: .peerWiFi) }
                self.dataEvent(.ready, kind: .peerWiFi)
            }
            listener.onAttemptFailed = { [weak self] _, observed in if let observed { self?.record(.pathObserved(observed, for: .peerWiFi)) } }
            listener.onFailure = { [weak self] _ in
                guard let self else { return }
                self.stopListener()  // a confirmed failure: the next open starts a new listener
                // The listener keeps running after it hands over a link; a link already bound
                // stays open and reports its own end, so only an open still waiting fails here
                // (as the iPhone's USB listener does).
                guard self.dataLinks[.peerWiFi] == nil else { return }
                self.driver.post(.dataFailed(.peerWiFi))
            }
            // RECOVERY.md edit 4 (W2.3 `listener`): the control always starts a new listener;
            // the variant reuses one already running for this authenticated control session,
            // keeping its advertisement. Every link still runs its own bound handshake.
            if Self.recovery.peerWiFiListenerOnOpen(listenerState()) == .reuse {
                listener.acceptNext()
            } else {
                let identity = self.identity
                do {
                    try listener.start(sessionHash: sessionHash) {
                        try SecureStreamSession(initiator: identity, gatewayKey: key, sessionHash: sessionHash, transport: .peerWiFi)
                    }
                    listenerSession = sessionHash
                } catch {
                    listenerSession = nil
                    driver.post(.dataFailed(.peerWiFi))
                }
            }
        case .bluetooth:
            // B2.4: an earlier session's sealed bytes never follow the new handshake.
            bleData?.close()
            guard let session = try? SecureStreamSession(initiator: identity, gatewayKey: key,
                                                         sessionHash: sessionHash, transport: .bluetooth) else {
                return driver.post(.dataFailed(.bluetooth))
            }
            // Stored, with its stream, before message 1 is written: the write can end the path
            // (a flow failure the pump reports), and that close must find this channel and
            // stream rather than be undone by storing them afterwards.
            let channel = BluetoothDataChannel(session: session) { [central = self.central] in
                (try? central.send($0, on: .data)) == true
            }
            bleData = channel
            // Only this stream may use or close the BLE path, as on the iPhone. Its close is like
            // a peer Wi-Fi or USB link closing under the mux: close and report it, so the
            // machine does not keep BLE active with nothing open.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.failBluetoothData() })
            channel.drain()
        case .usb:
            usb.open(sessionHash: sessionHash, identity: identity, gatewayKey: key,
                     onEvent: { [weak self] event in self?.dataEvent(event, kind: .usb) }) { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    self.assignIfChanged(\.usbNote, error.localizedDescription)
                    self.driver.post(.dataFailed(.usb))
                case .success(let link):
                    self.dataLinks[.usb] = link
                    self.streams[.usb] = RecordByteStream(link: link)
                }
            }
        }
    }

    func closeData(_ kind: TransportKind) {
        switch kind {
        case .peerWiFi:
            // RECOVERY.md edit 4: the control always stops the listener; the variant keeps it
            // while the same authenticated control session continues.
            if Self.recovery.peerWiFiListenerOnClose(listenerState()) == .stop { stopListener() }
            dataLinks.removeValue(forKey: .peerWiFi)?.close()
        case .bluetooth:
            bleData?.close()
            bleData = nil
            // B2.4: no boundary is agreed here, so only data not yet released to the radio is
            // dropped; a message already being written finishes, and the gateway drops it.
            central.cancelPendingData()
        case .usb:
            // Removing the link first means its `.closed` event does not report a failure.
            dataLinks.removeValue(forKey: .usb)?.close()
            usb.close()  // also abandons an open still waiting on usbmuxd
        }
        detach(kind)
    }

    /// Detaching the link suspends a resumable mux; it ends by its timeout or `retireMux` (R5).
    private func detach(_ kind: TransportKind) {
        streams.removeValue(forKey: kind)?.terminate(DataLinkClosed())
        muxAttachment.invalidate(kind)
        if awaitingResume == kind { awaitingResume = nil }
        updateRoutingReadiness()
    }

    /// The peer Wi-Fi listener as `RecoverySettings` sees it (RECOVERY.md edit 4).
    private func listenerState() -> PeerWiFiListenerState {
        PeerWiFiListenerState(running: listenerSession != nil,
                              sameControlSession: listenerSession != nil && listenerSession == secure?.sessionHash,
                              controlAuthenticated: driver.machine.peerMessagesAccepted)
    }

    /// Stops the peer Wi-Fi listener; the next open starts a new one. A link it already handed
    /// over stays open, so live data keeps the control-loss grace as before.
    private func stopListener() {
        listener.stop()
        listenerSession = nil
    }

    /// Runs the mux on the newly ready link, after it is ready (make before break). An
    /// existing mux waits for the iPhone's positions and resumes; otherwise a new one starts.
    private func attachMux(to kind: TransportKind) {
        guard let stream = streams[kind], let sessionHash = secure?.sessionHash else { return }
        if let mux, !mux.isClosed {
            awaitingResume = kind
            updateRoutingReadiness()
            // R5: a mux no link carries waits for the iPhone's positions only so long. An iPhone
            // that ended its mux (Stop, a client dropped past its grace, a protocol failure)
            // starts a new one that waits for this Mac and sends no positions. A mux still on a
            // live link keeps waiting, as before: the iPhone holds it there too.
            guard muxTransport == nil else { return }
            resumeWaitGeneration &+= 1
            let generation = resumeWaitGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.resumeWait) { [weak self] in
                guard let self, self.resumeWaitGeneration == generation, self.awaitingResume == kind,
                      self.muxTransport == nil, self.streams[kind] === stream, self.secure?.sessionHash == sessionHash else { return }
                self.retireMux()
                self.attachMux(to: kind)
            }
            return
        }
        let newMux = Mux(transport: stream, isOpener: true, queue: muxQueue,
                         sessionID: MuxSession.id(for: sessionHash), resumable: true)
        newMux.onClose = { [weak self, weak newMux] _ in
            DispatchQueue.main.async {
                if let self, let newMux, self.mux === newMux { self.retireMux() }
            }
        }
        newMux.onSuspend = { [weak self, weak newMux] _ in
            DispatchQueue.main.async {
                guard let self, let newMux, self.mux === newMux, newMux.isSuspended else { return }
                self.updateRoutingReadiness()
            }
        }
        let ticket = muxAttachment.begin(kind)
        mux = newMux
        proxy.mux = newMux
        newMux.start()
        proxy.endpoint.start()
        updateRoutingReadiness()
        confirmMuxAttachment(newMux, stream: stream, sessionHash: sessionHash, kind: kind, ticket: ticket)
    }

    /// The first record of a link that continues the mux: the iPhone's stream positions.
    private func resume(_ kind: TransportKind, with record: Data) {
        awaitingResume = nil
        guard let mux, let stream = streams[kind], let sessionHash = secure?.sessionHash,
              let positions = try? ResumeRecord.decode(record) else { return retireMux() }
        let ticket = muxAttachment.begin(kind)
        updateRoutingReadiness()
        let link = dataLinks[kind]
        mux.resume(on: stream, peerStreams: positions.map(\.muxState)) { [weak self] mine in
            let reply = try? ResumeRecord.encode(mine.map(StreamPosition.init))
            DispatchQueue.main.async {
                // Only on the link this resume ran on: a later BLE session of the same kind would
                // refuse it before its handshake (and fail), or carry it as mux data after.
                guard let self, self.mux === mux, self.muxAttachment.expects(ticket),
                      self.secure?.sessionHash == sessionHash, self.streams[kind] === stream else { return }
                guard let reply, kind == .bluetooth || link != nil else { return self.retireMux() }
                if kind == .bluetooth { self.sendBluetoothData(reply) } else { link?.send(reply) }
            }
        }
        confirmMuxAttachment(mux, stream: stream, sessionHash: sessionHash, kind: kind, ticket: ticket)
    }

    /// Start/resume enqueue their actual attachment on this serial Mux queue.
    /// The barrier follows that work and any locally queued resume announcement.
    /// Returning to main must recheck the receipt and concrete stream/session:
    /// a detach or replacement may have won while the Mux was attaching.
    private func confirmMuxAttachment(_ owner: Mux, stream: RecordByteStream, sessionHash: Data,
                                      kind: TransportKind, ticket: MacRelayAttachment.Ticket) {
        muxQueue.async { [weak self, weak owner, weak stream] in
            DispatchQueue.main.async {
                guard let self, let owner, let stream, self.mux === owner,
                      self.streams[kind] === stream, self.secure?.sessionHash == sessionHash,
                      self.driver.machine.active == kind, !owner.isClosed, !owner.isSuspended,
                      self.muxAttachment.confirm(ticket) else { return }
                self.updateRoutingReadiness()
                self.applyKeepAwake()
            }
        }
    }

    private func retireMux() {
        retireOptInRelayDNS()
        mux?.close()
        mux = nil
        muxAttachment.invalidate()
        awaitingResume = nil
        proxy.mux = nil
        proxy.stop()
        updateRoutingReadiness()
    }

    /// A session refusal or a backlog overflow closes and reports the path; the channel throws
    /// each failure once, so this runs at most once per session.
    private func sendBluetoothData(_ bytes: Data) {
        do { try bleData?.send(bytes) } catch { failBluetoothData() }
    }

    /// Closes BLE data and reports it failed to the driver.
    private func failBluetoothData() {
        closeData(.bluetooth)
        driver.post(.dataFailed(.bluetooth))
    }

    /// A record for the mux, or the iPhone's stream positions when a resume is awaited.
    private func deliver(_ record: Data, on kind: TransportKind) {
        if awaitingResume == kind { resume(kind, with: record) } else { streams[kind]?.deliver(record) }
    }

    private func dataEvent(_ event: PeerWiFiLinkEvent, kind: TransportKind) {
        switch event {
        case .ready:
            driver.post(.dataReady(kind))
            if driver.machine.active == kind { attachMux(to: kind) }
        case .pathRejected, .closed:
            // The mux suspends and waits for the fallback link to resume it.
            detach(kind)
            if dataLinks.removeValue(forKey: kind) != nil { driver.post(.dataFailed(kind)) }
        case .data(let bytes):
            deliver(bytes, on: kind)
        }
    }

    private func receivedBluetoothData(_ bytes: Data) {
        guard let channel = bleData else { return }
        // A failed handshake, tampering, replay or backlog overflow closes and reports the path,
        // as a failed send does, so nothing of the failed session lingers under the mux. The
        // channel writes its output (the key confirmation) first and returns nothing if that
        // write closed the path, so a closed session is not reported ready.
        guard let inbound = try? channel.receive(bytes) else { return failBluetoothData() }
        if inbound.becameEstablished { dataEvent(.ready, kind: .bluetooth) }
        // Delivery can close the path, or replace it with a new session: stop there.
        for record in inbound.records where bleData === channel { deliver(record, on: .bluetooth) }
    }

    // MARK: WakeScheduler

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        wake.schedule(at: time, now: now, fire)
    }

    private func record(_ event: TraceEvent) { trace.record(event, now: now) }

    // MARK: Pairing

    private func beginPairingExchange() {
        var initiator = PairingInitiator(localStatic: identity.privateKey)
        guard let commitment = try? initiator.commit() else { return endPairing("Pairing could not start.") }
        pairing = (initiator, nil)
        sendPairing(.commit(commitment))
    }

    private func sendPairing(_ message: PairingMessage) {
        _ = try? central.send(message.encoded(), on: .control)
    }

    /// Runs one step of the code confirmation and performs what it asks for.
    private func confirm(_ step: (inout PairingConfirmation) -> [PairingConfirmation.Action]) {
        guard var current = pairing, var confirmation = current.confirmation else { return }
        let actions = step(&confirmation)
        current.confirmation = confirmation
        pairing = current
        perform(actions)
    }

    private func receivedPairing(_ bytes: Data) {
        guard pairingMode, var current = pairing, let message = try? PairingMessage(decoding: bytes) else { return }
        let now = self.now
        switch message {
        case .offer(let offer):
            guard current.confirmation == nil, let result = try? current.initiator.reveal(after: offer) else {
                return endPairing("Pairing failed.")
            }
            let (reveal, outcome) = result
            let phone = DeviceIdentity.peerID(for: outcome.remoteStatic)
            guard !pendingRemovals.contains(phone) else {
                sendPairing(.abort)
                return endPairing("Finish removing this iPhone before pairing with it again.")
            }
            confirmingPhone = phone
            current.confirmation = PairingConfirmation(outcome: outcome, now: now, timeout: Self.pairingTimeout)
            pairing = current
            // R1: nothing else calls the confirmation's tick; its deadline runs from here.
            armPairingDeadline(after: Self.pairingTimeout)
            pairingCode = outcome.code
            pairingMessage = "Check that your iPhone shows the same code."
            sendPairing(.reveal(reveal))
        case .confirm(let tag):
            confirm { $0.receivedPeerConfirmation(tag, now: now) }
        case .abort:
            // R2: an abort before any offer is a refused commit: this iPhone has no pairing
            // window open. Look for another one instead of ending the pairing.
            if current.confirmation == nil, let device = gatewayDevice { return pairingRefused(by: device) }
            endPairing("Pairing was cancelled on the iPhone.")
        case .commit, .reveal:
            endPairing("Pairing failed.")
        }
    }

    private func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .sendConfirmation(let tag):
                sendPairing(.confirm(tag))
            case .store(let remoteStatic):
                let peer = DeviceIdentity.peerID(for: remoteStatic)
                guard !pendingRemovals.contains(peer) else {
                    sendPairing(.abort)
                    endPairing("Finish removing this iPhone before pairing with it again.")
                    continue
                }
                // As on the iPhone: a pairing the Keychain refused is not kept or used.
                guard (try? store.addPaired(publicKey: remoteStatic)) != nil else {
                    sendPairing(.abort)
                    endPairing("Pairing could not be saved on this Mac. Nothing was paired.")
                    continue
                }
                if !pairedPhones.contains(peer) { pairedPhones.append(peer) }
                selectedPhone = peer
                // Rebuild the authorized peer set, not the live connection. CoreBluetooth
                // need not send another state callback after pairing: preserve its actual last
                // observation (including off/unknown), the selected mode and cable presence.
                let observedBluetooth = driver.machine.bluetooth
                driver = makeDriver(pairedPeers: Set(pairedPhones))
                driver.post(.bluetoothChanged(observedBluetooth))
                driver.post(.usbAttachment(usb.attachment.isAttached))
                endPairing("Paired.")
            case .abort:
                sendPairing(.abort)
                endPairing("Pairing failed. Nothing was saved.")
            }
        }
    }

    /// - Parameter flush: let a queued confirmation or abort reach the iPhone first (R3); false
    ///   when the BLE flow itself failed.
    private func endPairing(_ message: String?, flush: Bool = true) {
        pairingMode = false
        confirmingPhone = nil
        pairingGeneration &+= 1
        pairingDeadlineToken &+= 1
        pairingRefusals = [:]
        pairing = nil
        pairingCode = nil
        pairingMessage = message
        if flush { central.disconnect(flushingControlWithin: Self.controlFlushLimit) } else { central.disconnect() }
        gatewayDevice = nil
    }

    /// R2: `device` refused the commit (no pairing window open). Leave it, skip it for
    /// `pairingRetryAfter`, and scan on; then scan afresh, since a scan reports each peripheral
    /// once and its window may have opened since. Bounded by the pairing deadline.
    private func pairingRefused(by device: UUID) {
        pairing = nil
        pairingRefusals[device] = now + Self.pairingRetryAfter
        central.disconnect()
        gatewayDevice = nil
        central.startScanning()
        let generation = pairingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pairingRetryAfter) { [weak self] in
            guard let self, self.pairingMode, self.pairingGeneration == generation, self.gatewayDevice == nil else { return }
            self.central.stopScanning()
            self.central.startScanning()
        }
    }

    /// R1: at `delay`, a pairing that never reached a code ends (no iPhone was ready, or the
    /// link never came up), and one showing a code runs its confirmation's timeout.
    private func armPairingDeadline(after delay: TimeInterval) {
        pairingDeadlineToken &+= 1
        let token = pairingDeadlineToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1) { [weak self] in
            guard let self, self.pairingMode, self.pairingDeadlineToken == token else { return }
            guard self.pairing?.confirmation != nil else {
                if self.pairing != nil { self.sendPairing(.abort) }
                return self.endPairing("No iPhone was ready to pair. On your iPhone, tap Pair a Mac, then try again.")
            }
            self.confirm { $0.tick(now: self.now) }
            // Not yet due on this clock: look again shortly.
            if self.pairingMode, self.pairingDeadlineToken == token { self.armPairingDeadline(after: 1) }
        }
    }
}

/// What the menu shows about traffic. Rates are offered demand per direction over the last
/// sample window; session bytes count from Connect; duration from the first moment the
/// session had Internet.
struct TrafficSummary: Equatable {
    var uplinkBytesPerSecond: Double?
    var downlinkBytesPerSecond: Double?
    var sessionBytesUp: UInt64 = 0
    var sessionBytesDown: UInt64 = 0
    var openConnections = 0
    var connectedFor: TimeInterval?
    var activeTransport: TransportKind?
}
