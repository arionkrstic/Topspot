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
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring, the sealed-credit plumbing and the B2.4 room check, data cut
/// and quiet-disconnect changes are not yet compiled either.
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
    /// Called when buffered data may have drained or credit arrived, so a caller whose
    /// `send(_:on: .data)` returned false can try again with the same bytes.
    public var onDataSpace: (() -> Void)?
    /// Seals a credit grant's plaintext in the authenticated control session, returning the
    /// sealed control message, or nil while there is no session (the grant stays owed). Called
    /// only under sealed credit, from inside this central's write pump: it must seal and
    /// return, and must not call back into this central.
    public var sealCredit: ((Data) -> Data?)?

    private let queue: DispatchQueue
    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [BLEChannel: CBCharacteristic] = [:]
    private var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength,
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
    private let clock: () -> TimeInterval

    /// - Parameter restoreIdentifier: enables CoreBluetooth state restoration where supported.
    public init(queue: DispatchQueue, restoreIdentifier: String? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.queue = queue
        self.clock = clock
        super.init()
        var options: [String: Any] = [:]
        #if os(iOS)
        if let restoreIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
        #endif
        manager = CBCentralManager(delegate: self, queue: queue, options: options)
    }

    public func startScanning() {
        guard manager.state == .poweredOn else { return }
        manager.scanForPeripherals(withServices: [TopspotGATT.service], options: nil)
    }

    public func stopScanning() { manager.stopScan() }

    /// Connects to a previously discovered or retrieved gateway, from a clean state. Starts a
    /// new link generation: a link still current is ended quietly first.
    public func connect(_ identifier: UUID) {
        guard let target = manager.retrievePeripherals(withIdentifiers: [identifier]).first else { return }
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
    /// loss) nor resets a newer `connect(_:)` to the same gateway.
    public func disconnect() {
        if let peripheral { endQuietly(peripheral) }
        peripheral = nil
        lossReported = true
        resetLink()
    }

    /// Queues a message. Data is a byte stream, split into flow-sized messages and queued
    /// all or nothing. Returns false when the send buffer or control queue is full
    /// (backpressure). A control message sealed before this call should check
    /// `canQueueControl(byteCount:)` first, or go through `sendSealedControl`.
    @discardableResult
    public func send(_ message: Data, on channel: BLEChannel) throws -> Bool {
        let queued: Bool
        switch channel {
        case .control: queued = try flow.sendControl(message)
        case .data: queued = try flow.enqueueDataStream(message, now: clock())
        }
        pump()
        return queued
    }

    /// Whether `send(_:on: .control)` would queue a `byteCount`-byte control message now.
    /// Exact and cheap; for a message sealed by the control session pass
    /// `BLESealedControl.sealedLength(plaintextLength:)` (plaintext + 1 + 16). Stays true until
    /// something is queued or the write length changes, both only on this central's queue.
    public func canQueueControl(byteCount: Int) -> Bool { flow.canQueueControl(byteCount: byteCount) }

    /// Checks room, seals and queues one control message with nothing in between, so no Noise
    /// nonce is ever spent on a message the queue refuses. Room is reserved for
    /// `BLESealedControl.sealedLength(plaintextLength:)` bytes. Returns false, without calling
    /// `seal`, when the control queue lacks room (backpressure, nothing spent: not control loss),
    /// and false when `seal` returns nil (nothing sealed). Throws `controlMessageTooLarge` before
    /// sealing if the message can never fit, rethrows `seal`'s error, and throws
    /// `sealedControlTooLarge` or `sealedControlNotQueued` if the sealed message could not be
    /// queued after sealing: then a nonce was spent and control is lost. `seal` runs outside this
    /// central's flow access and may store the session it advanced; it must not call back into
    /// this central. After queuing, the pump may seal an owed credit grant through `sealCredit`,
    /// which sees the session `seal` stored.
    @discardableResult
    public func sendSealedControl(plaintextLength: Int, seal: () throws -> Data?) throws -> Bool {
        let reserved = BLESealedControl.sealedLength(plaintextLength: plaintextLength)
        guard reserved <= flow.configuration.maximumControlMessageLength else {
            throw BLEFlowError.controlMessageTooLarge(reserved)
        }
        guard flow.canQueueControl(byteCount: reserved) else { return false }
        guard let sealed = try seal() else { return false }
        try flow.queueSealedControl(sealed, reservedLength: reserved)
        pump()
        return true
    }

    /// Drops data not yet released to the radio (`BLEFlowEndpoint.cancelPendingData()`) and
    /// returns its size. A message already being written finishes, so the gateway's reassembly and
    /// both credit counts stay whole without any boundary. Use it when a BLE data session ends
    /// with no agreed boundary (a failure, a close); the gateway app drops the finished message
    /// because its own session for it is gone or refuses it.
    @discardableResult
    public func cancelPendingData() -> Int {
        let dropped = flow.cancelPendingData()
        pump()
        return dropped
    }

    /// Cuts this end's BLE data stream at an agreed boundary (`BLEFlowEndpoint.cutPendingData()`):
    /// every data byte not yet written is dropped, a message part-written included; control is never
    /// touched; credit for dropped bytes is refunded, so the next data session starts with all
    /// the credit the gateway granted. Call it just before queuing the control message that marks
    /// the boundary; the gateway must call `discardInboundData()` when it reads that message, or a
    /// part-written message fails its flow (fail closed). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func cutPendingData() -> BLEDataCut {
        let cut = flow.cutPendingData()
        pump()
        return cut
    }

    /// Drops a partly received data message and any unread data at the gateway's boundary
    /// (`BLEFlowEndpoint.discardInboundData()`), returning their credit. Call it when the control
    /// message that marks the gateway's boundary is read, before any later data fragment is.
    /// May seal an owed credit grant through `sealCredit`.
    @discardableResult
    public func discardInboundData() -> Int {
        let dropped = flow.discardInboundData()
        pump()
        return dropped
    }

    public var queuedDataBytes: Int { flow.metrics(now: clock()).queuedDataBytes }

    /// Queue, credit and traffic figures for the demand policy.
    public var flowMetrics: BLEFlowMetrics { flow.metrics(now: clock()) }

    /// How this link's credit grants travel; `awaitingAuthentication` until negotiated.
    public var creditMode: BLECreditMode { flow.creditMode }

    /// Call once the gateway's capability advert has opened under the control session:
    /// `sealed` if it advertised `ControlFeatures.sealedCredit`. Only the first call on a link
    /// counts. A violation fails the flow and is reported through `onProtocolError`.
    public func negotiateCredit(sealed: Bool) {
        do {
            try flow.negotiateCredit(sealed: sealed)
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
            return
        } catch {}
        pump()
        onDataSpace?()
    }

    /// A grant the control session opened (`BLECreditGrant.isGrant`). A violation fails the
    /// flow and is reported through `onProtocolError`.
    public func receiveSealedCredit(_ plaintext: Data) {
        let inbound: BLEFlowInbound?
        do {
            inbound = try flow.receiveSealedGrant(plaintext)
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
            return
        } catch {
            return
        }
        guard inbound == .creditGranted else { return }
        pump()
        onDataSpace?()
    }

    private func resetLink() {
        characteristics = [:]
        linkReady = false
        connected = false
        flow = BLEFlowEndpoint(configuration: flow.configuration,
                               maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    }

    /// Under sealed credit, seals the grant this end owes and queues it ahead of data. The
    /// endpoint reserved room first, so a sealed grant is never dropped after it spent a
    /// control-session nonce; if queuing still fails the flow is failed and reported.
    private func stageSealedGrant() {
        guard let grant = flow.sealedGrantDue(), let sealed = sealCredit?(grant.encoded()) else { return }
        do {
            try flow.queueSealedGrant(grant, sealed: sealed)
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
        } catch {}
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

    private func pump() {
        guard linkReady, let peripheral, peripheral.state == .connected else { return }
        stageSealedGrant()
        // A sealed grant that failed to queue reports the failure, and the app may end the link.
        guard linkReady else { return }
        while peripheral.canSendWriteWithoutResponse, let fragment = flow.peekFragment() {
            guard let channel = BLEChannel(rawValue: fragment[fragment.startIndex] & 0x3F),
                  let characteristic = characteristics[channel] else { return }
            // Both characteristics accept writes without response; control order and
            // integrity are checked by the authenticated layer above.
            peripheral.writeValue(fragment, for: characteristic, type: .withoutResponse)
            flow.commitFragment(fragment)
        }
    }

    /// Hands every received data message up; reading returns credit, sent by `pump`.
    private func deliverData() {
        while let message = flow.readData() { onMessage?(.data, message) }
        pump()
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
        guard characteristics.count == BLEChannel.allCases.count else {
            manager.cancelPeripheralConnection(peripheral)
            return
        }
        flow.updateMaximumWriteLength(peripheral.maximumWriteValueLength(for: .withoutResponse))
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrentLink(peripheral), isCurrent(characteristic) else { return }
        let subscribed = characteristics.values.filter(\.isNotifying).count
        if error == nil, subscribed == BLEChannel.allCases.count, !linkReady {
            linkReady = true
            onLinkReady?(peripheral.identifier)
            pump()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrentLink(peripheral), isCurrent(characteristic), error == nil, let value = characteristic.value,
              let expected = TopspotGATT.channel(for: characteristic.uuid) else { return }
        if let flags = value.first, flags & 0x3F != expected.rawValue {
            onProtocolError?(.framing(.unknownChannel(flags & 0x3F)))
            return
        }
        do {
            switch try flow.receive(value, now: clock()) {
            case .control(let message)?: onMessage?(.control, message)
            case .dataAvailable?: deliverData()
            case .creditGranted?:
                pump()
                onDataSpace?()
            case nil: break
            }
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
        } catch {}
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard isCurrentLink(peripheral) else { return }
        pump()
        onDataSpace?()
    }
}
#endif
