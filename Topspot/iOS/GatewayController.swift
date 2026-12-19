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
/// Status: not yet compiled on an Apple SDK.
final class GatewayController: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status: GatewaySessionStatus = .stopped
    @Published private(set) var cellularAvailable = false
    @Published private(set) var pairedClients: [PeerID] = []
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingMessage: String?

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
    private var muxes: [TransportKind: Mux] = [:]
    private let muxQueue = DispatchQueue(label: "topspot.gateway.mux")
    private lazy var socks: SOCKS5Server = {
        var configuration = SOCKS5Server.Configuration()
        configuration.listens = false
        configuration.loopbackOnly = true
        configuration.strictCellular = true
        configuration.refuseLocalDestinations = true
        return SOCKS5Server(configuration: configuration, authenticator: nil)
    }()
    private var window = PairingWindow()
    private var pairing: (responder: PairingResponder, confirmation: PairingConfirmation?)?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(store: DeviceStore = KeychainDeviceStore(service: (Bundle.main.bundleIdentifier ?? "topspot") + ".keys")) {
        self.store = store
        identity = (try? store.identity()) ?? DeviceIdentity()
        let peers = (try? store.pairedPeers()) ?? []
        pairedClients = Array(peers).sorted { $0.raw < $1.raw }
        gateway = GatewayMachine(pairedClients: peers, localTransports: [.bluetooth, .peerWiFi, .usb])
        wirePeripheral()
        cellularMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.cellularAvailable = path.status == .satisfied
                self.apply(self.gateway.handle(.cellularChanged(path.status == .satisfied), now: self.now))
            }
        }
        cellularMonitor.start(queue: .main)
    }

    // MARK: User actions

    func start() {
        // iOS exposes no public signal for a cable to a Mac; the Mac detects it through
        // usbmuxd and USB is used only when the user selects it there.
        apply(gateway.handle(.usbAttachment(true), now: now))
        try? socks.start()
        apply(gateway.handle(.userStart, now: now))
        running = true
    }

    /// Ends every client session and data path.
    func stop() {
        apply(gateway.handle(.userStop, now: now))
        secure = nil
        socks.stop()
        running = false
    }

    func openPairingWindow() {
        guard window.open(now: now) else {
            pairingMessage = "Too many failed attempts. Try again in a few minutes."
            return
        }
        pairingMessage = "On your Mac, choose Pair an iPhone."
        peripheral.startAdvertising()
    }

    func answerPairingCode(matches: Bool) {
        guard var current = pairing, var confirmation = current.confirmation else { return }
        let actions = confirmation.userAnswered(codesMatch: matches, now: now)
        current.confirmation = confirmation
        pairing = current
        perform(actions)
    }

    func revoke(_ client: PeerID) {
        try? store.revoke(client)
        pairedClients.removeAll { $0 == client }
        apply(gateway.handle(.clientRevoked(client), now: now))
    }

    // MARK: Bluetooth

    private func wirePeripheral() {
        peripheral.onClientSubscribed = { [weak self] _ in
            guard let self else { return }
            self.secure = SecureControlResponder(identity: self.identity, pairedPublicKeys: (try? self.store.pairedKeys()) ?? [])
            self.apply(self.gateway.handle(.controlConnected, now: self.now))
        }
        peripheral.onClientGone = { [weak self] _ in
            guard let self else { return }
            self.secure = nil
            self.bleData = nil
            if self.pairing != nil { self.endPairing("The Mac disconnected.", failed: true) }
            self.apply(self.gateway.handle(.controlLost, now: self.now))
        }
        peripheral.onMessage = { [weak self] channel, bytes in self?.received(bytes, on: channel) }
        peripheral.onProtocolError = { [weak self] _ in
            guard let self else { return }
            self.secure = nil
            self.apply(self.gateway.handle(.controlLost, now: self.now))
        }
    }

    private func received(_ bytes: Data, on channel: BLEChannel) {
        if channel == .data { return receivedBluetoothData(bytes) }
        if PairingMessage.isPairing(bytes) { return receivedPairing(bytes) }
        guard var link = secure else { return }
        do {
            switch try link.receive(bytes) {
            case .reply(let reply):
                secure = link
                _ = try? peripheral.send(reply, on: .control)
                if let client = link.peer { apply(gateway.handle(.clientAuthenticated(client), now: now)) }
            case .control(let plaintext):
                secure = link
                let message = try ControlCodec.decode(plaintext)
                apply(gateway.handle(.received(message), now: now))
            }
        } catch {
            // Unknown Mac, tampering or malformed control: drop the session.
            secure = nil
            apply(gateway.handle(.controlLost, now: now))
        }
    }

    // MARK: Gateway effects

    private func apply(_ effects: [GatewayEffect]) {
        status = gateway.status
        for effect in effects {
            switch effect {
            case .startAdvertising:
                peripheral.startAdvertising()
            case .stopAdvertising:
                peripheral.stop()
            case .send(let message):
                guard var link = secure, let bytes = try? ControlCodec.encode(message),
                      let sealed = try? link.seal(bytes) else { continue }
                secure = link
                _ = try? peripheral.send(sealed, on: .control)
            case .armData(let kind):
                arm(kind)
            case .closeData(let kind):
                close(kind)
            case .disconnectControl:
                secure = nil
            case .wake(let time):
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - now)) { [weak self] in
                    guard let self else { return }
                    self.apply(self.gateway.handle(.tick, now: self.now))
                }
            }
        }
        status = gateway.status
    }

    private func arm(_ kind: TransportKind) {
        guard let sessionHash = secure?.sessionHash, let client = gateway.client,
              let clientKey = try? store.publicKey(for: client) else { return }
        func makeSession() -> SecureStreamSession? {
            try? SecureStreamSession(responder: identity, clientKey: clientKey, sessionHash: sessionHash, armed: kind)
        }
        switch kind {
        case .peerWiFi:
            dialer.onEndpoint = { [weak self] endpoint in
                guard let self, self.dataLinks[.peerWiFi] == nil, let session = makeSession() else { return }
                self.dialer.stop()
                self.attach(self.dialer.connection(to: endpoint), session: session, kind: .peerWiFi, start: true)
            }
            dialer.start(sessionHash: sessionHash)
        case .usb:
            usbListener.onConnection = { [weak self] connection in
                guard let self, self.dataLinks[.usb] == nil, let session = makeSession() else {
                    connection.cancel()
                    return
                }
                self.attach(connection, session: session, kind: .usb, start: true)
            }
            try? usbListener.start()
        case .bluetooth:
            bleData = makeSession()
            streams[.bluetooth] = RecordByteStream(sendRecord: { [weak self] bytes in
                DispatchQueue.main.async { self?.sendBluetoothData(bytes) }
                return true
            }, closeLink: { [weak self] in DispatchQueue.main.async { self?.close(.bluetooth) } })
        }
    }

    private func attach(_ connection: NWConnection, session: SecureStreamSession, kind: TransportKind, start: Bool) {
        let link = SecureConnection(connection: connection, session: session, queue: .main)
        dataLinks[kind] = link
        streams[kind] = RecordByteStream(sendRecord: { [weak link] bytes in
            DispatchQueue.main.async { link?.send(bytes) }
            return link != nil
        }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
        link.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready:
                self.apply(self.gateway.handle(.dataLinkBound(kind), now: self.now))
                if self.gateway.active == kind { self.startMux(on: kind) }
            case .pathRejected, .closed:
                self.endMux(on: kind)
                if self.dataLinks.removeValue(forKey: kind) != nil {
                    self.apply(self.gateway.handle(.dataLinkClosed(kind), now: self.now))
                }
            case .data(let bytes):
                self.streams[kind]?.deliver(bytes)
            }
        }
        if start { link.start() }
    }

    private func startMux(on kind: TransportKind) {
        guard let stream = streams[kind] else { return }
        let mux = Mux(transport: stream, isOpener: false, queue: muxQueue)
        mux.onOpen = { [weak self] port, muxStream in
            // The Mac may only reach the SOCKS port; anything else is refused.
            guard port == LocalProxySOCKS.port, let self else { muxStream.cancel(); return }
            self.socks.accept(muxStream)
        }
        mux.start()
        muxes[kind] = mux
    }

    private func endMux(on kind: TransportKind) {
        streams.removeValue(forKey: kind)?.terminate(DataLinkClosed())
        muxes.removeValue(forKey: kind)?.close()
    }

    private func close(_ kind: TransportKind) {
        endMux(on: kind)
        switch kind {
        case .peerWiFi: dialer.stop()
        case .usb: usbListener.stop()
        case .bluetooth: bleData = nil
        }
        dataLinks.removeValue(forKey: kind)?.close()
    }

    private func receivedBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            let wasEstablished = session.isEstablished
            let records = try session.receive(bytes)
            let output = session.takeOutput()
            if !output.isEmpty { _ = try? peripheral.send(output, on: .data) }
            bleData = session
            if !wasEstablished && session.isEstablished {
                apply(gateway.handle(.dataLinkBound(.bluetooth), now: now))
                if gateway.active == .bluetooth { startMux(on: .bluetooth) }
            }
            records.forEach { streams[.bluetooth]?.deliver($0) }
        } catch {
            bleData = nil
            apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
        }
    }

    private func sendBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        do {
            try session.send(bytes)
            bleData = session
            _ = try peripheral.send(session.takeOutput(), on: .data)
        } catch {
            close(.bluetooth)
            apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
        }
    }

    // MARK: Pairing

    private func receivedPairing(_ bytes: Data) {
        guard let message = try? PairingMessage(decoding: bytes) else { return }
        switch message {
        case .commit(let commitment):
            guard pairing == nil, window.beginAttempt(now: now) else {
                _ = try? peripheral.send(PairingMessage.abort.encoded(), on: .control)
                return
            }
            var responder = PairingResponder(localStatic: identity.privateKey)
            guard let offer = try? responder.respond(toCommitment: commitment) else { return endPairing("Pairing failed.", failed: true) }
            pairing = (responder, nil)
            _ = try? peripheral.send(PairingMessage.offer(offer).encoded(), on: .control)
        case .reveal(let reveal):
            guard var current = pairing, current.confirmation == nil else { return }
            guard let outcome = try? current.responder.finish(reveal: reveal) else {
                return endPairing("Pairing failed.", failed: true)
            }
            current.confirmation = PairingConfirmation(outcome: outcome, now: now)
            pairing = current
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

    private func perform(_ actions: [PairingConfirmation.Action]) {
        for action in actions {
            switch action {
            case .sendConfirmation(let tag):
                _ = try? peripheral.send(PairingMessage.confirm(tag).encoded(), on: .control)
            case .store(let remoteStatic):
                try? store.addPaired(publicKey: remoteStatic)
                let client = DeviceIdentity.peerID(for: remoteStatic)
                if !pairedClients.contains(client) { pairedClients.append(client) }
                apply(gateway.handle(.clientPaired(client), now: now))
                window.recordSuccess()
                endPairing("Paired.", failed: false)
            case .abort:
                _ = try? peripheral.send(PairingMessage.abort.encoded(), on: .control)
                endPairing("Pairing failed. Nothing was saved.", failed: true)
            }
        }
    }

    private func endPairing(_ message: String, failed: Bool) {
        if failed { window.recordFailure(now: now) }
        pairing = nil
        pairingCode = nil
        pairingMessage = message
        if !running { peripheral.stopAdvertising() }
    }
}

/// The only mux port the gateway serves: its SOCKS5 server.
enum LocalProxySOCKS {
    static let port: UInt16 = 7890
}
