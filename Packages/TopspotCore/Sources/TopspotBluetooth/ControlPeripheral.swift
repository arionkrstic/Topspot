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
/// Status: written against the public CoreBluetooth API; not yet compiled on an Apple SDK.
/// The `BLEFlowEndpoint` wiring, the sealed-credit plumbing and the B2.4 room check, data cut
/// and quiet client loss are not yet compiled either.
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
    /// The app has declared the current client's control lost: no `onClientGone` for it, and
    /// nothing more is read from it. Queued control (a goodbye) still drains to it.
    private var clientLossReported = false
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
    /// all or nothing. Returns false when the send buffer or control queue is full. A control
    /// message sealed before this call should check `canQueueControl(byteCount:)` first, or go
    /// through `sendSealedControl`.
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
    /// something is queued or the write length changes, both only on this peripheral's queue.
    public func canQueueControl(byteCount: Int) -> Bool { flow.canQueueControl(byteCount: byteCount) }

    /// Checks room, seals and queues one control message with nothing in between, so no Noise
    /// nonce is ever spent on a message the queue refuses. Room is reserved for
    /// `BLESealedControl.sealedLength(plaintextLength:)` bytes. Returns false, without calling
    /// `seal`, when the control queue lacks room (backpressure, nothing spent: not control loss),
    /// and false when `seal` returns nil (nothing sealed). Throws `controlMessageTooLarge` before
    /// sealing if the message can never fit, rethrows `seal`'s error, and throws
    /// `sealedControlTooLarge` or `sealedControlNotQueued` if the sealed message could not be
    /// queued after sealing: then a nonce was spent and control is lost. `seal` runs outside this
    /// peripheral's flow access and may store the session it advanced; it must not call back
    /// into this peripheral. After queuing, the pump may seal an owed credit grant through
    /// `sealCredit`, which sees the session `seal` stored.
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
    /// returns its size. A message already being sent finishes, so the Mac's reassembly and
    /// both credit counts stay whole without any boundary. Use it when a BLE data session ends
    /// with no agreed boundary (a failure, a close); the Mac app drops the finished message
    /// because its own session for it is gone or refuses it.
    @discardableResult
    public func cancelPendingData() -> Int {
        let dropped = flow.cancelPendingData()
        pump()
        return dropped
    }

    /// Cuts this end's BLE data stream at an agreed boundary (`BLEFlowEndpoint.cutPendingData()`):
    /// every data byte not yet sent is dropped, a message part-sent included; control is never
    /// touched; credit for dropped bytes is refunded, so the next data session starts with all
    /// the credit the Mac granted. Call it just before queuing the control message that marks
    /// the boundary; the Mac must call `discardInboundData()` when it reads that message, or a
    /// part-sent message fails its flow (fail closed). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func cutPendingData() -> BLEDataCut {
        let cut = flow.cutPendingData()
        pump()
        return cut
    }

    /// Drops a partly received data message and any unread data at the Mac's boundary
    /// (`BLEFlowEndpoint.discardInboundData()`), returning their credit. Call it when the control
    /// message that marks the Mac's boundary is read, before any later data fragment is.
    /// May seal an owed credit grant through `sealCredit`.
    @discardableResult
    public func discardInboundData() -> Int {
        let dropped = flow.discardInboundData()
        pump()
        return dropped
    }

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
        // A client the app declared lost stays lost until it is dropped (the service reset).
        guard !clientLossReported else { return }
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
            guard !clientLossReported, request.central.identifier == client?.identifier,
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
