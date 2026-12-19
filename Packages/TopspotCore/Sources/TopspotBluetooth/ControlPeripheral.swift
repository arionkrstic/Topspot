#if canImport(CoreBluetooth) && !os(macOS)
import CoreBluetooth
import Foundation
import TopspotCore

/// iPhone side (peripheral) of the BLE link. Advertises the Topspot service and moves
/// `BLEFragmenter` fragments to and from one subscribed client at a time. Like the
/// central, it proves no identity; the session layer authenticates before anything
/// beyond control messages is allowed.
///
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// Background advertising needs the `bluetooth-peripheral` background mode and is limited
/// by iOS (service UUIDs move to an overflow area); measure before relying on it.
public final class ControlPeripheral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    public var onClientSubscribed: ((UUID) -> Void)?
    public var onClientGone: ((UUID) -> Void)?
    public var onMessage: ((BLEChannel, Data) -> Void)?
    public var onProtocolError: ((BLEFramingError) -> Void)?

    private let queue: DispatchQueue
    private var manager: CBPeripheralManager!
    private var characteristics: [BLEChannel: CBMutableCharacteristic] = [:]
    private var client: CBCentral?
    private var subscribed: Set<BLEChannel> = []
    private var outbox = BLEOutbox(maximumWriteLength: BLEFragmenter.minimumWriteLength)
    private var reassembler = BLEReassembler()
    private let clock: () -> TimeInterval
    private var wantsAdvertising = false

    public init(queue: DispatchQueue, restoreIdentifier: String? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.queue = queue
        self.clock = clock
        super.init()
        var options: [String: Any] = [:]
        if let restoreIdentifier { options[CBPeripheralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
        manager = CBPeripheralManager(delegate: self, queue: queue, options: options)
    }

    public func startAdvertising() {
        wantsAdvertising = true
        publishIfReady()
    }

    public func stopAdvertising() {
        wantsAdvertising = false
        manager.stopAdvertising()
    }

    /// Ends the gateway: stops advertising and forgets the client. Callers send a
    /// `goodbye` control message first so the client reports the stop accurately.
    public func stop() {
        stopAdvertising()
        manager.removeAllServices()
        characteristics = [:]
        dropClient()
    }

    @discardableResult
    public func send(_ message: Data, on channel: BLEChannel) throws -> Bool {
        let queued = try outbox.enqueue(message, on: channel)
        pump()
        return queued
    }

    public var queuedDataBytes: Int { outbox.queuedDataBytes }

    private func publishIfReady() {
        guard manager.state == .poweredOn, wantsAdvertising else { return }
        if characteristics.isEmpty {
            let control = CBMutableCharacteristic(type: TopspotGATT.control,
                                                  properties: [.writeWithoutResponse, .notify],
                                                  value: nil, permissions: [.writeable])
            let data = CBMutableCharacteristic(type: TopspotGATT.data,
                                               properties: [.writeWithoutResponse, .notify],
                                               value: nil, permissions: [.writeable])
            let service = CBMutableService(type: TopspotGATT.service, primary: true)
            service.characteristics = [control, data]
            characteristics = [.control: control, .data: data]
            manager.add(service)
            return  // advertise once the service is added
        }
        if !manager.isAdvertising {
            manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [TopspotGATT.service]])
        }
    }

    private func dropClient() {
        if let client { onClientGone?(client.identifier) }
        client = nil
        subscribed = []
        outbox = BLEOutbox(maximumWriteLength: BLEFragmenter.minimumWriteLength)
        reassembler.reset()
    }

    private func pump() {
        guard let client, subscribed.count == BLEChannel.allCases.count else { return }
        while let fragment = outbox.peek() {
            guard let channel = BLEChannel(rawValue: fragment[fragment.startIndex] & 0x3F),
                  let characteristic = characteristics[channel] else {
                _ = outbox.next()
                continue
            }
            // false means the transmit queue is full; resume in peripheralManagerIsReady.
            guard manager.updateValue(fragment, for: characteristic, onSubscribedCentrals: [client]) else { return }
            _ = outbox.next()
        }
    }
}

extension ControlPeripheral: CBPeripheralManagerDelegate {
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        onAvailability?(BluetoothAvailability(peripheral.state))
        if peripheral.state == .poweredOn {
            publishIfReady()
        } else {
            characteristics = [:]
            dropClient()
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        if let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService],
           let service = services.first(where: { $0.uuid == TopspotGATT.service }) {
            for case let characteristic as CBMutableCharacteristic in service.characteristics ?? [] {
                if let channel = TopspotGATT.channel(for: characteristic.uuid) { characteristics[channel] = characteristic }
            }
        }
        wantsAdvertising = dict[CBPeripheralManagerRestoredStateAdvertisementDataKey] != nil
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        publishIfReady()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didSubscribeTo characteristic: CBCharacteristic) {
        guard let channel = TopspotGATT.channel(for: characteristic.uuid) else { return }
        if let current = client, current.identifier != central.identifier {
            // One client per gateway link in this phase (X1 adds isolated multi-client).
            return
        }
        client = central
        subscribed.insert(channel)
        outbox.updateMaximumWriteLength(max(BLEFragmenter.minimumWriteLength, central.maximumUpdateValueLength))
        if subscribed.count == BLEChannel.allCases.count {
            onClientSubscribed?(central.identifier)
            pump()
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard central.identifier == client?.identifier else { return }
        dropClient()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.central.identifier == client?.identifier,
                  let expected = TopspotGATT.channel(for: request.characteristic.uuid),
                  let value = request.value else { continue }
            do {
                guard let result = try reassembler.accept(value, now: clock()) else { continue }
                if result.0 != expected {
                    onProtocolError?(.unknownChannel(result.0.rawValue))
                    continue
                }
                onMessage?(result.0, result.1)
            } catch let framing as BLEFramingError {
                onProtocolError?(framing)
            } catch {}
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        pump()
    }
}
#endif
