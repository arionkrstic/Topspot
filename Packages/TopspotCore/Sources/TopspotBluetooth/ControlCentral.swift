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
/// Credit (B2.3): each link starts with `BLECreditMode.awaitingAuthentication`, so no data
/// credit moves before the app has authenticated the gateway. The app then calls
/// `negotiateCredit(sealed:)` from the gateway's capability advert, seals the grants this end
/// owes through `sealCredit`, and passes opened grants to `receiveSealedCredit(_:)`.
///
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring and the sealed-credit plumbing are not yet compiled either.
public final class ControlCentral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    /// A gateway advertising the Topspot service was seen. Identity is not yet proven.
    public var onDiscovered: ((UUID) -> Void)?
    public var onLinkReady: ((UUID) -> Void)?
    /// Control is gone. Called once per link; the error is `ControlServiceInvalidated`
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
    /// Disconnects this central asked for after already reporting the loss; their
    /// callbacks must not report it again or reset a newer connection.
    private var quietDisconnects = 0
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

    /// Connects to a previously discovered or retrieved gateway, from a clean state.
    public func connect(_ identifier: UUID) {
        guard let target = manager.retrievePeripherals(withIdentifiers: [identifier]).first else { return }
        resetLink()
        peripheral = target
        target.delegate = self
        lossReported = false
        manager.connect(target, options: nil)
    }

    public func disconnect() {
        if let peripheral { manager.cancelPeripheralConnection(peripheral) }
        resetLink()
    }

    /// Queues a message. Data is a byte stream, split into flow-sized messages and queued
    /// all or nothing. Returns false when the send buffer or control queue is full
    /// (backpressure).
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

    /// Resets the link and reports its loss, once per link.
    private func linkLost(_ peripheral: CBPeripheral, _ error: Error?) {
        resetLink()
        guard !lossReported else { return }
        lossReported = true
        onLinkLost?(peripheral.identifier, error)
    }

    /// Whether a callback belongs to the current gateway.
    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        self.peripheral.map { $0 === peripheral || $0.identifier == peripheral.identifier } ?? false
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
        if ended.contains(central.state), let peripheral {
            quietDisconnects = 0
            linkLost(peripheral, nil)
        }
        onAvailability?(BluetoothAvailability(central.state))
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            resetLink()
            peripheral = restored
            restored.delegate = self
            lossReported = false
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        onDiscovered?(peripheral.identifier)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else { return }
        // A quiet disconnect still owed would have arrived before this connection.
        quietDisconnects = 0
        resetLink()
        lossReported = false
        peripheral.discoverServices([TopspotGATT.service])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isCurrent(peripheral) else { return }
        linkLost(peripheral, error)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard isCurrent(peripheral) else { return }
        if quietDisconnects > 0 {
            // The end of a link whose loss was already reported. A newer connection may
            // be pending; leave its state alone.
            quietDisconnects -= 1
            return
        }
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
        guard isCurrent(peripheral), invalidatedServices.contains(where: { $0.uuid == TopspotGATT.service }) else { return }
        linkLost(peripheral, ControlServiceInvalidated())
        if peripheral.state == .connected || peripheral.state == .connecting {
            quietDisconnects += 1
            manager.cancelPeripheralConnection(peripheral)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral) else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == TopspotGATT.service }) else {
            manager.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([TopspotGATT.control, TopspotGATT.data], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard isCurrent(peripheral), service.uuid == TopspotGATT.service else { return }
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
        guard isCurrent(peripheral), isCurrent(characteristic) else { return }
        let subscribed = characteristics.values.filter(\.isNotifying).count
        if error == nil, subscribed == BLEChannel.allCases.count, !linkReady {
            linkReady = true
            onLinkReady?(peripheral.identifier)
            pump()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral), isCurrent(characteristic), error == nil, let value = characteristic.value,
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
        guard isCurrent(peripheral) else { return }
        pump()
        onDataSpace?()
    }
}
#endif
