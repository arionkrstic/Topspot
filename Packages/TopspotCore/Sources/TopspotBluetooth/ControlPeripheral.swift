#if canImport(CoreBluetooth) && !os(macOS)
import CoreBluetooth
import Foundation
import TopspotCore

/// iPhone side (peripheral) of the BLE link. Advertises the Topspot service and moves
/// `BLEFragmenter` fragments to and from one subscribed client at a time. Like the
/// central, it proves no identity; the session layer authenticates before anything
/// beyond control messages is allowed.
///
/// Fragments pass through a `BLEFlowEndpoint`: control first, data paced by
/// `peripheralManagerIsReady` and the Mac's credit grants, credit returned as received data
/// is handed to `onMessage`.
///
/// Credit (B2.3): each client starts with `BLECreditMode.awaitingAuthentication`, so no data
/// credit moves before the app has authenticated the Mac. The app then calls
/// `negotiateCredit(sealed:)` from the Mac's capability advert, seals the grants this end
/// owes through `sealCredit`, and passes opened grants to `receiveSealedCredit(_:)`.
///
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring and the sealed-credit plumbing are not yet compiled either.
/// Background advertising needs the `bluetooth-peripheral` background mode and is limited
/// by iOS (service UUIDs move to an overflow area); measure before relying on it.
public final class ControlPeripheral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    public var onClientSubscribed: ((UUID) -> Void)?
    public var onClientGone: ((UUID) -> Void)?
    public var onMessage: ((BLEChannel, Data) -> Void)?
    /// Framing, credit or envelope violation. The flow is failed; drop the client.
    public var onProtocolError: ((BLEFlowError) -> Void)?
    /// Called when buffered data may have drained or credit arrived, so a caller whose
    /// `send(_:on: .data)` returned false can try again with the same bytes.
    public var onDataSpace: (() -> Void)?
    /// Seals a credit grant's plaintext in the authenticated control session, returning the
    /// sealed control message, or nil while there is no session (the grant stays owed). Called
    /// only under sealed credit, from inside this peripheral's write pump: it must seal and
    /// return, and must not call back into this peripheral.
    public var sealCredit: ((Data) -> Data?)?

    private let queue: DispatchQueue
    private var manager: CBPeripheralManager!
    private var characteristics: [BLEChannel: CBMutableCharacteristic] = [:]
    private var client: CBCentral?
    private var subscribed: Set<BLEChannel> = []
    private var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength,
                                       creditMode: .awaitingAuthentication)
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

    /// Queues a message. Data is a byte stream, split into flow-sized messages and queued
    /// all or nothing. Returns false when the send buffer or control queue is full.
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

    /// How this client's credit grants travel; `awaitingAuthentication` until negotiated.
    public var creditMode: BLECreditMode { flow.creditMode }

    /// Call once the Mac's capability advert has opened under the control session: `sealed`
    /// if it advertised `ControlFeatures.sealedCredit`. Only the first call per client counts.
    /// A violation fails the flow and is reported through `onProtocolError`.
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

    private func pump() {
        guard client != nil, subscribed.count == BLEChannel.allCases.count else { return }
        stageSealedGrant()
        // A sealed grant that failed to queue reports the failure, and the app may drop the client.
        guard let client, subscribed.count == BLEChannel.allCases.count else { return }
        while let fragment = flow.peekFragment() {
            // Dropping a fragment would desynchronise reassembly and credit, so wait instead.
            guard let channel = BLEChannel(rawValue: fragment[fragment.startIndex] & 0x3F),
                  let characteristic = characteristics[channel] else { return }
            // false means the transmit queue is full; resume in peripheralManagerIsReady.
            guard manager.updateValue(fragment, for: characteristic, onSubscribedCentrals: [client]) else { return }
            flow.commitFragment(fragment)
        }
    }

    /// Hands every received data message up; reading returns credit, sent by `pump`.
    private func deliverData() {
        while let message = flow.readData() { onMessage?(.data, message) }
        pump()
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
        flow.updateMaximumWriteLength(central.maximumUpdateValueLength)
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
            if let flags = value.first, flags & 0x3F != expected.rawValue {
                onProtocolError?(.framing(.unknownChannel(flags & 0x3F)))
                continue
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
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        pump()
        onDataSpace?()
    }
}
#endif
