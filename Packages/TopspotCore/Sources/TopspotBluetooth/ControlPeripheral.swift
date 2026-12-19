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
/// Client loss is reported once per client through `onClientGone` (unsubscribe, Bluetooth
/// state change or `stop()`), and never for a client the app has already declared lost with
/// `markClientLossReported()` (B2.4). Room before sealing and data boundaries work as on
/// `ControlCentral`: `canQueueControl(byteCount:)`, `sendSealedControl(plaintextLength:seal:)`,
/// `cutPendingData()`, `discardInboundData()` and `cancelPendingData()`.
///
/// Radio use (P2.4, docs/RADIO.md): the service UUID alone is advertised, only while the app
/// wants it (`startAdvertising()` until `stopAdvertising()` or `stop()`) and no client holds the
/// link; advertising resumes when the client is dropped. State restoration restores the service
/// but never re-arms advertising: a relaunched app is not serving until the user starts it.
/// `prefersLowLatency` asks for fast or power-saving connection events for the client.
///
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring, the sealed-credit plumbing, the B2.4 room check, data cut
/// and quiet client loss and the P2.4 advertising and latency changes are not yet compiled
/// either.
/// Background advertising needs the `bluetooth-peripheral` background mode and is limited
/// by iOS (service UUIDs move to an overflow area); measure before relying on it.
public final class ControlPeripheral: NSObject {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    public var onClientSubscribed: ((UUID) -> Void)?
    /// The client is gone. Called at most once per client, and never after
    /// `markClientLossReported()` for that client.
    public var onClientGone: ((UUID) -> Void)?
    public var onMessage: ((BLEChannel, Data) -> Void)?
    /// Framing, credit or envelope violation. The flow is failed; drop the client.
    public var onProtocolError: ((BLEFlowError) -> Void)?
    /// Buffered data may have drained or credit arrived: retry a refused `send(_:on: .data)`.
    public var onDataSpace: (() -> Void)?
    /// Seals a grant's plaintext in the control session, or nil while there is none. Called only
    /// under sealed credit, from inside the write pump: it must seal and return, and must not
    /// call back into this peripheral (`BLELinkCore`).
    public var sealCredit: ((Data) -> Data?)?

    private var manager: CBPeripheralManager!
    private var characteristics: [BLEChannel: CBMutableCharacteristic] = [:]
    private var client: CBCentral?
    private var subscribed: Set<BLEChannel> = []
    /// The app has declared the current client's control lost: no `onClientGone` for it, and
    /// nothing more is read from it. Queued control (a goodbye) still drains to it.
    private var clientLossReported = false
    var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    let clock: () -> TimeInterval
    /// The app wants the gateway discoverable; advertising runs only while no client holds the link.
    private var wantsAdvertising = false

    /// Connection events the current and later clients should get (P2.4): true asks for
    /// `.low` latency (fast, for link setup and BLE data), false for `.high` (power-saving, for
    /// control alone). Nil, the default, leaves the latency the Mac chose. Applied when a
    /// client has subscribed to both characteristics and whenever it changes.
    public var prefersLowLatency: Bool? {
        didSet { if prefersLowLatency != oldValue { requestLatency() } }
    }

    public init(queue: DispatchQueue, restoreIdentifier: String? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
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
        publishIfReady()
    }

    /// Ends the gateway: stops advertising and forgets the client. Callers send a
    /// `goodbye` control message first so the client reports the stop accurately.
    public func stop() {
        stopAdvertising()
        manager.removeAllServices()
        characteristics = [:]
        dropClient()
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
    /// on this peripheral's queue.
    public func canQueueControl(byteCount: Int) -> Bool { flow.canQueueControl(byteCount: byteCount) }

    /// Checks room, seals and queues one control message with nothing in between, so no Noise
    /// nonce is spent on a message the queue refuses. False without calling `seal` when there is
    /// no room (backpressure, not control loss). A throw after sealing means control is lost.
    /// `seal` must not call back into this peripheral. Full contract:
    /// `BLELinkCore.linkSendSealedControl(plaintextLength:seal:)`.
    @discardableResult
    public func sendSealedControl(plaintextLength: Int, seal: () throws -> Data?) throws -> Bool {
        try linkSendSealedControl(plaintextLength: plaintextLength, seal: seal)
    }

    /// Drops data not yet released to the radio and returns its size
    /// (`BLEFlowEndpoint.cancelPendingData()`). A message already being sent finishes, so the
    /// Mac's reassembly and both credit counts stay whole: for a data session that ends with no
    /// agreed boundary; the Mac app drops the finished message its own session refuses.
    @discardableResult
    public func cancelPendingData() -> Int { pumping { flow.cancelPendingData() } }

    /// Cuts this end's data stream at an agreed boundary (`BLEFlowEndpoint.cutPendingData()`):
    /// unsent data is dropped, a part-sent message included, and its credit refunded; control is
    /// untouched. Call it just before queuing the control message that marks the boundary; the
    /// Mac must call `discardInboundData()` when it reads that message, or a part-sent message
    /// fails its flow (fail closed). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func cutPendingData() -> BLEDataCut { pumping { flow.cutPendingData() } }

    /// At the Mac's boundary control message, before any later data fragment is read: drops a
    /// partly received data message and unread data, returning their credit
    /// (`BLEFlowEndpoint.discardInboundData()`). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func discardInboundData() -> Int { pumping { flow.discardInboundData() } }

    /// The app has already declared this client's control lost (a protocol failure, a goodbye,
    /// Stop, a revoked or replaced client): `onClientGone` will not fire for it, whether it
    /// unsubscribes, Bluetooth changes state or the app calls `stop()`, and its writes and
    /// re-subscriptions are ignored until it is dropped. Control already queued (a goodbye)
    /// still drains to it. A central that subscribes after the client is dropped (normally after
    /// the app's service reset) is a new client and is reported as usual.
    public func markClientLossReported() {
        guard client != nil else { return }
        clientLossReported = true
    }

    public var queuedDataBytes: Int { flow.metrics(now: clock()).queuedDataBytes }

    /// Queue, credit and traffic figures for the demand policy.
    public var flowMetrics: BLEFlowMetrics { flow.metrics(now: clock()) }

    /// How this client's credit grants travel; `awaitingAuthentication` until negotiated.
    public var creditMode: BLECreditMode { flow.creditMode }

    /// Call once the Mac's capability advert has opened under the control session: `sealed`
    /// if it advertised `ControlFeatures.sealedCredit`. Only the first call per client counts.
    /// A violation fails the flow and is reported through `onProtocolError`.
    public func negotiateCredit(sealed: Bool) { linkNegotiateCredit(sealed: sealed) }

    /// A grant the control session opened (`BLECreditGrant.isGrant`). A violation fails the
    /// flow and is reported through `onProtocolError`.
    public func receiveSealedCredit(_ plaintext: Data) { linkReceiveSealedCredit(plaintext) }

    /// Publishes the service and advertises while wanted and no client holds the link, and
    /// stops advertising otherwise. One client at a time (X1 adds more), so an advertisement
    /// during a session would only draw connections that are refused.
    private func publishIfReady() {
        guard manager.state == .poweredOn else { return }
        guard wantsAdvertising, !isLinkOpen else { return manager.stopAdvertising() }
        if characteristics.isEmpty {
            // Writes without response and notifications on both (GATT.swift says why).
            let make = { (uuid: CBUUID) in
                CBMutableCharacteristic(type: uuid, properties: [.writeWithoutResponse, .notify], value: nil, permissions: [.writeable])
            }
            let control = make(TopspotGATT.control), data = make(TopspotGATT.data)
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

    /// Forgets the client and resets the flow, reporting the loss first unless the app already
    /// declared it. Reported before the reset, as before B2.4, so anything the app queues from
    /// inside `onClientGone` goes into the old flow and is discarded with it, never sent to the
    /// next client.
    private func dropClient() {
        if let client, !clientLossReported {
            // Counted as reported first, so a `stop()` from inside the callback stays quiet.
            clientLossReported = true
            onClientGone?(client.identifier)
        }
        client = nil
        subscribed = []
        clientLossReported = false
        resetFlow()
        // Discoverable again, so the Mac can reconnect (P2.4).
        publishIfReady()
    }

    private func requestLatency() {
        guard let prefersLowLatency, let client, isLinkOpen else { return }
        manager.setDesiredConnectionLatency(prefersLowLatency ? .low : .high, for: client)
    }
}

extension ControlPeripheral: BLELinkCore {
    var isLinkOpen: Bool { client != nil && subscribed.count == BLEChannel.allCases.count }
    /// `updateValue` itself says when the transmit queue is full.
    var canWrite: Bool { true }

    func write(_ fragment: Data, on channel: BLEChannel) -> Bool {
        guard let client, let characteristic = characteristics[channel] else { return false }
        // false means the transmit queue is full; resume in peripheralManagerIsReady.
        return manager.updateValue(fragment, for: characteristic, onSubscribedCentrals: [client])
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
        // A relaunched app is not serving, so a restored advertisement stops once Bluetooth is
        // on (`publishIfReady`); the app advertises again when the user starts or pairs (P2.4).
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
        // A client the app declared lost stays lost until it is dropped (the service reset).
        guard !clientLossReported else { return }
        client = central
        subscribed.insert(channel)
        flow.updateMaximumWriteLength(central.maximumUpdateValueLength)
        if subscribed.count == BLEChannel.allCases.count {
            publishIfReady()  // stops advertising while this client holds the link
            requestLatency()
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
            guard !clientLossReported, request.central.identifier == client?.identifier,
                  let expected = TopspotGATT.channel(for: request.characteristic.uuid),
                  let value = request.value else { continue }
            linkReceive(value, on: expected)
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        linkWritable()
    }
}
#endif
