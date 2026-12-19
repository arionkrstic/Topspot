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
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring is not yet compiled either.
public final class ControlCentral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    /// A gateway advertising the Topspot service was seen. Identity is not yet proven.
    public var onDiscovered: ((UUID) -> Void)?
    public var onLinkReady: ((UUID) -> Void)?
    public var onLinkLost: ((UUID, Error?) -> Void)?
    public var onMessage: ((BLEChannel, Data) -> Void)?
    /// Framing, credit or envelope violation. The flow is failed; disconnect.
    public var onProtocolError: ((BLEFlowError) -> Void)?
    /// Called when buffered data may have drained or credit arrived, so a caller whose
    /// `send(_:on: .data)` returned false can try again with the same bytes.
    public var onDataSpace: (() -> Void)?

    private let queue: DispatchQueue
    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [BLEChannel: CBCharacteristic] = [:]
    private var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength)
    /// Both notifications are on, so the gateway has registered this client and will
    /// accept its writes. Nothing is written before then, so no grant can be lost.
    private var linkReady = false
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

    /// Connects to a previously discovered or retrieved gateway.
    public func connect(_ identifier: UUID) {
        guard let target = manager.retrievePeripherals(withIdentifiers: [identifier]).first else { return }
        peripheral = target
        target.delegate = self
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

    private func resetLink() {
        characteristics = [:]
        linkReady = false
        flow = BLEFlowEndpoint(configuration: flow.configuration,
                               maximumWriteLength: BLEFragmenter.minimumWriteLength)
    }

    private func pump() {
        guard linkReady, let peripheral, peripheral.state == .connected else { return }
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
        onAvailability?(BluetoothAvailability(central.state))
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            peripheral = restored
            restored.delegate = self
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        onDiscovered?(peripheral.identifier)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([TopspotGATT.service])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        resetLink()
        onLinkLost?(peripheral.identifier, error)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        resetLink()
        onLinkLost?(peripheral.identifier, error)
    }
}

extension ControlCentral: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == TopspotGATT.service }) else {
            manager.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([TopspotGATT.control, TopspotGATT.data], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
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
        let subscribed = characteristics.values.filter(\.isNotifying).count
        if error == nil, subscribed == BLEChannel.allCases.count, !linkReady {
            linkReady = true
            onLinkReady?(peripheral.identifier)
            pump()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value,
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
        pump()
        onDataSpace?()
    }
}
#endif
