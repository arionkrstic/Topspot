#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import TopspotCore

/// Mac side (central) of the BLE link. Finds a Topspot gateway, subscribes to its
/// characteristics and moves `BLEFragmenter` fragments both ways through a
/// `BLEFlowEndpoint`: control first, data paced by write readiness and by the iPhone's
/// credit grants, and credit returned as received data is handed to `onMessage`. It
/// authenticates nothing: identity is proven above it, and nothing here grants data access.
///
/// Control loss is reported once per link through `onLinkLost`: on a disconnect, a
/// failed connection, or the gateway invalidating or removing the Topspot service
/// (`peripheral(_:didModifyServices:)`, which the gateway uses to drop a client). Every
/// loss resets the characteristics and the flow, so the next link starts clean, and
/// callbacks from the old service's characteristics are ignored.
///
/// `disconnect()` is quiet (B2.4): the app calls it when it has already declared control lost
/// (or never had a link), so the link it ends never reports `onLinkLost`. Links are told apart
/// by generation: each `connect(_:)` starts a new one, and a callback from a superseded link
/// (its late `didDisconnect`, or delegate callbacks before the new link's `didConnect`) is
/// ignored, even when the gateway keeps the same identifier. CoreBluetooth gives callbacks no
/// link token, but delivers them in order on `queue`, so a link this central ended itself owes
/// exactly the `didDisconnect` that arrives before any later `didConnect` for that identifier.
///
/// Room and boundaries (B2.4): `canQueueControl(byteCount:)` and
/// `sendSealedControl(plaintextLength:seal:)` let the app avoid sealing (spending a Noise
/// nonce on) a control message the queue would refuse; `cutPendingData()` and
/// `discardInboundData()` cut an abandoned BLE data session's bytes at an agreed boundary, and
/// `cancelPendingData()` drops unsent data where there is no boundary.
///
/// Credit (B2.3): each link starts with `BLECreditMode.awaitingAuthentication`, so no data
/// credit moves before the app has authenticated the gateway. The app then calls
/// `negotiateCredit(sealed:)` from the gateway's capability advert, seals the grants this end
/// owes through `sealCredit`, and passes opened grants to `receiveSealedCredit(_:)`.
///
/// Radio use (P2.4, docs/RADIO.md): one scan, filtered by the Topspot service and without
/// duplicates, runs only between `startScanning()` and the next `stopScanning()`, `connect(_:)`
/// or `disconnect()`; fragments are sized to `maximumWriteValueLength(for: .withoutResponse)`
/// read once both notifications are on, when the MTU exchange is over.
///
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring, the sealed-credit plumbing, the B2.4 room check, data cut
/// and quiet-disconnect changes and the P2.4 scan and write-length changes are not yet compiled
/// either.
public final class ControlCentral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    /// A gateway advertising the Topspot service was seen. Identity is not yet proven.
    public var onDiscovered: ((UUID) -> Void)?
    public var onLinkReady: ((UUID) -> Void)?
    /// Control is gone. Called at most once per link, never for a link ended by
    /// `disconnect()`, and never for a superseded link; the error is `ControlServiceInvalidated`
    /// when the gateway withdrew the service. Rediscover by scanning again.
    public var onLinkLost: ((UUID, Error?) -> Void)?
    public var onMessage: ((BLEChannel, Data) -> Void)?
    /// Framing, credit or envelope violation. The flow is failed; disconnect.
    public var onProtocolError: ((BLEFlowError) -> Void)?
    /// Buffered data may have drained or credit arrived: retry a refused `send(_:on: .data)`.
    public var onDataSpace: (() -> Void)?
    /// Seals a grant's plaintext in the control session, or nil while there is none. Called only
    /// under sealed credit, from inside the write pump: it must seal and return, and must not
    /// call back into this central (`BLELinkCore`).
    public var sealCredit: ((Data) -> Data?)?

    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [BLEChannel: CBCharacteristic] = [:]
    var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    /// Both notifications are on, so the gateway has registered this client and will
    /// accept its writes. Nothing is written before then, so no grant can be lost.
    private var linkReady = false
    /// The current link's loss has been reported, or there is no link.
    private var lossReported = true
    /// `didConnect` has arrived for the current link. Peripheral callbacks before it come from a
    /// superseded link of the same gateway and are ignored.
    private var connected = false
    /// `didDisconnect` callbacks owed, by gateway identifier, for links this central ended
    /// itself after their loss was reported or with no loss to report (`disconnect()`, a
    /// withdrawn service). Each one is consumed silently, so it can neither report a second loss
    /// nor reset a newer link of the same gateway. A `didConnect` for the identifier clears its
    /// count, because callbacks arrive in order and an owed one would have come first.
    private var owedQuietDisconnects: [UUID: Int] = [:]
    /// The app asked for a scan and has not since stopped it or started a connection, so a scan
    /// asked for while Bluetooth is off starts when it comes on (P2.4).
    private var wantsScan = false
    let clock: () -> TimeInterval

    /// - Parameter restoreIdentifier: enables CoreBluetooth state restoration where supported.
    public init(queue: DispatchQueue, restoreIdentifier: String? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
        super.init()
        var options: [String: Any] = [:]
        #if os(iOS)
        if let restoreIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
        #endif
        manager = CBCentralManager(delegate: self, queue: queue, options: options)
    }

    /// Scans for gateways advertising the Topspot service, each reported once (no
    /// `AllowDuplicates`), until `stopScanning()`, `connect(_:)` or `disconnect()`.
    public func startScanning() {
        wantsScan = true
        scanIfWanted()
    }

    public func stopScanning() {
        wantsScan = false
        if manager.isScanning { manager.stopScan() }
    }

    /// Connects to a previously discovered or retrieved gateway, from a clean state, and stops
    /// scanning. Starts a new link generation: a link still current is ended quietly first.
    public func connect(_ identifier: UUID) {
        guard let target = manager.retrievePeripherals(withIdentifiers: [identifier]).first else { return }
        stopScanning()
        if let current = peripheral { endQuietly(current) }
        resetLink()
        peripheral = target
        target.delegate = self
        lossReported = false
        manager.connect(target, options: nil)
    }

    /// Ends the current link without reporting it: call it when the app has already declared
    /// control lost, or wants no report (pairing ended, a fallback to scanning). The link's
    /// later `didDisconnect` is consumed, so it neither fires `onLinkLost` (a second control
    /// loss) nor resets a newer `connect(_:)` to the same gateway. Also stops a scan, so a
    /// session ended while still looking for its gateway leaves the radio idle (P2.4).
    public func disconnect() {
        stopScanning()
        if let peripheral { endQuietly(peripheral) }
        peripheral = nil
        lossReported = true
        resetLink()
    }

    /// Queues a message: data as a byte stream split into flow-sized messages, all or nothing;
    /// control ahead of all data. False is backpressure (send buffer or control queue full). A
    /// control message sealed before this call should check `canQueueControl(byteCount:)` first,
    /// or go through `sendSealedControl`.
    @discardableResult
    public func send(_ message: Data, on channel: BLEChannel) throws -> Bool { try linkSend(message, on: channel) }

    /// Whether `send(_:on: .control)` would queue a `byteCount`-byte control message now; for a
    /// sealed one pass `BLESealedControl.sealedLength(plaintextLength:)` (plaintext + 1 + 16).
    /// Exact and cheap; holds until something is queued or the write length changes, both only
    /// on this central's queue.
    public func canQueueControl(byteCount: Int) -> Bool { flow.canQueueControl(byteCount: byteCount) }

    /// Checks room, seals and queues one control message with nothing in between, so no Noise
    /// nonce is spent on a message the queue refuses. False without calling `seal` when there is
    /// no room (backpressure, not control loss). A throw after sealing means control is lost.
    /// `seal` must not call back into this central. Full contract:
    /// `BLELinkCore.linkSendSealedControl(plaintextLength:seal:)`.
    @discardableResult
    public func sendSealedControl(plaintextLength: Int, seal: () throws -> Data?) throws -> Bool {
        try linkSendSealedControl(plaintextLength: plaintextLength, seal: seal)
    }

    /// Drops data not yet released to the radio and returns its size
    /// (`BLEFlowEndpoint.cancelPendingData()`). A message already being sent finishes, so the
    /// gateway's reassembly and both credit counts stay whole: for a data session that ends with no
    /// agreed boundary; the gateway app drops the finished message its own session refuses.
    @discardableResult
    public func cancelPendingData() -> Int { pumping { flow.cancelPendingData() } }

    /// Cuts this end's data stream at an agreed boundary (`BLEFlowEndpoint.cutPendingData()`):
    /// unsent data is dropped, a part-sent message included, and its credit refunded; control is
    /// untouched. Call it just before queuing the control message that marks the boundary; the
    /// gateway must call `discardInboundData()` when it reads that message, or a part-sent message
    /// fails its flow (fail closed). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func cutPendingData() -> BLEDataCut { pumping { flow.cutPendingData() } }

    /// At the gateway's boundary control message, before any later data fragment is read: drops a
    /// partly received data message and unread data, returning their credit
    /// (`BLEFlowEndpoint.discardInboundData()`). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func discardInboundData() -> Int { pumping { flow.discardInboundData() } }

    public var queuedDataBytes: Int { flow.metrics(now: clock()).queuedDataBytes }

    /// Queue, credit and traffic figures for the demand policy.
    public var flowMetrics: BLEFlowMetrics { flow.metrics(now: clock()) }

    /// How this link's credit grants travel; `awaitingAuthentication` until negotiated.
    public var creditMode: BLECreditMode { flow.creditMode }

    /// Call once the gateway's capability advert has opened under the control session:
    /// `sealed` if it advertised `ControlFeatures.sealedCredit`. Only the first call on a link
    /// counts. A violation fails the flow and is reported through `onProtocolError`.
    public func negotiateCredit(sealed: Bool) { linkNegotiateCredit(sealed: sealed) }

    /// A grant the control session opened (`BLECreditGrant.isGrant`). A violation fails the
    /// flow and is reported through `onProtocolError`.
    public func receiveSealedCredit(_ plaintext: Data) { linkReceiveSealedCredit(plaintext) }

    private func scanIfWanted() {
        guard wantsScan, manager.state == .poweredOn else { return }
        manager.scanForPeripherals(withServices: [TopspotGATT.service], options: nil)
    }

    private func resetLink() {
        characteristics = [:]
        linkReady = false
        connected = false
        resetFlow()
    }

    /// Cancels `target`'s connection, owing its `didDisconnect` if one will come.
    private func endQuietly(_ target: CBPeripheral) {
        if target.state == .connected || target.state == .connecting {
            owedQuietDisconnects[target.identifier, default: 0] += 1
        }
        manager.cancelPeripheralConnection(target)
    }

    /// Consumes an owed `didDisconnect` for `identifier`, if there is one.
    private func consumeQuietDisconnect(_ identifier: UUID) -> Bool {
        guard let owed = owedQuietDisconnects[identifier], owed > 0 else { return false }
        owedQuietDisconnects[identifier] = owed > 1 ? owed - 1 : nil
        return true
    }

    /// Ends the current link and reports its loss, once per link. The link is cleared before
    /// `onLinkLost` runs, so a `connect(_:)` the app makes from inside it starts a new
    /// generation that nothing here touches afterwards. `cancel` also ends the radio link
    /// quietly (a withdrawn service).
    private func linkLost(_ peripheral: CBPeripheral, _ error: Error?, cancel: Bool = false) {
        resetLink()
        if cancel { endQuietly(peripheral) }
        self.peripheral = nil
        guard !lossReported else { return }
        lossReported = true
        onLinkLost?(peripheral.identifier, error)
    }

    /// Whether a central-manager callback belongs to the current gateway.
    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        self.peripheral.map { $0 === peripheral || $0.identifier == peripheral.identifier } ?? false
    }

    /// Whether a peripheral callback belongs to the current, connected link rather than a
    /// superseded one of the same gateway.
    private func isCurrentLink(_ peripheral: CBPeripheral) -> Bool {
        connected && isCurrent(peripheral)
    }

    /// Whether a characteristic is one of the current link's, not a stale one from a
    /// service the gateway invalidated.
    private func isCurrent(_ characteristic: CBCharacteristic) -> Bool {
        characteristics.values.contains { $0 === characteristic }
    }
}

extension ControlCentral: BLELinkCore {
    var isLinkOpen: Bool { linkReady && peripheral?.state == .connected }
    var canWrite: Bool { peripheral?.canSendWriteWithoutResponse == true }

    func write(_ fragment: Data, on channel: BLEChannel) -> Bool {
        guard let peripheral, let characteristic = characteristics[channel] else { return false }
        peripheral.writeValue(fragment, for: characteristic, type: .withoutResponse)
        return true
    }
}

extension ControlCentral: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // Bluetooth turning off, resetting or losing authorization ends every
        // connection, and CoreBluetooth need not call didDisconnect for them, so report
        // the loss here. `.unknown` (as at launch) is not a loss.
        let ended: Set<CBManagerState> = [.poweredOff, .resetting, .unauthorized, .unsupported]
        if ended.contains(central.state) {
            owedQuietDisconnects.removeAll()
            if let peripheral { linkLost(peripheral, nil) }
        }
        scanIfWanted()
        onAvailability?(BluetoothAvailability(central.state))
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            resetLink()
            peripheral = restored
            restored.delegate = self
            lossReported = false
            connected = restored.state == .connected
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        onDiscovered?(peripheral.identifier)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else { return }
        // A quiet disconnect still owed would have arrived before this connection.
        owedQuietDisconnects[peripheral.identifier] = nil
        resetLink()
        lossReported = false
        connected = true
        peripheral.discoverServices([TopspotGATT.service])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // Not consumed as quiet: cancelling a pending connection does not report a failure,
        // so a failure here belongs to the current attempt.
        guard isCurrent(peripheral), !connected else { return }
        linkLost(peripheral, error)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // The end of a link this central ended itself (its loss already reported, or none to
        // report). A newer connection to the same gateway may be pending; leave it alone.
        if consumeQuietDisconnect(peripheral.identifier) { return }
        guard isCurrent(peripheral) else { return }
        linkLost(peripheral, error)
    }
}

/// The gateway invalidated or removed the Topspot service while this central used it.
public struct ControlServiceInvalidated: Error {}

extension ControlCentral: CBPeripheralDelegate {
    /// The gateway removes and re-adds its service to drop a client (iOS has no public
    /// call to disconnect one central), and a gateway restart invalidates it too. Either
    /// way this session's control is gone: report the loss now, reset the flow, and
    /// disconnect, so the next link is a fresh connection, discovery and handshake
    /// (the app rediscovers by scanning on `onLinkLost`).
    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard isCurrentLink(peripheral), invalidatedServices.contains(where: { $0.uuid == TopspotGATT.service }) else { return }
        // Cancelled before the loss is reported, so a reconnect from inside `onLinkLost`
        // is never cancelled by this link's teardown.
        linkLost(peripheral, ControlServiceInvalidated(), cancel: true)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrentLink(peripheral) else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == TopspotGATT.service }) else {
            manager.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([TopspotGATT.control, TopspotGATT.data], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard isCurrentLink(peripheral), service.uuid == TopspotGATT.service else { return }
        for characteristic in service.characteristics ?? [] {
            guard let channel = TopspotGATT.channel(for: characteristic.uuid) else { continue }
            characteristics[channel] = characteristic
            peripheral.setNotifyValue(true, for: characteristic)
        }
        if characteristics.count != BLEChannel.allCases.count { manager.cancelPeripheralConnection(peripheral) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrentLink(peripheral), isCurrent(characteristic) else { return }
        let subscribed = characteristics.values.filter(\.isNotifying).count
        if error == nil, subscribed == BLEChannel.allCases.count, !linkReady {
            linkReady = true
            // Read here rather than at discovery: the MTU exchange is over by now, and nothing
            // has been written yet (P2.4).
            flow.updateMaximumWriteLength(peripheral.maximumWriteValueLength(for: .withoutResponse))
            onLinkReady?(peripheral.identifier)
            pump()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrentLink(peripheral), isCurrent(characteristic), error == nil, let value = characteristic.value,
              let expected = TopspotGATT.channel(for: characteristic.uuid) else { return }
        linkReceive(value, on: expected)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard isCurrentLink(peripheral) else { return }
        linkWritable()
    }
}
#endif
