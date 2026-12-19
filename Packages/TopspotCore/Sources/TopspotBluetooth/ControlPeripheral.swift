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
/// is handed to `onMessage`. The flow API (sealed credit, room before sealing, data
/// boundaries) is the base class's, `BLELinkCore`, shared with `ControlCentral`.
///
/// Client loss is reported once per client through `onClientGone` (unsubscribe, Bluetooth
/// state change, `stop()`, or the held central subscribing again to a characteristic it is
/// already subscribed to, which is a new link: SECURITY.md gap 12), and never for a client the
/// app has already declared lost with `markClientLossReported()` (B2.4). Every loss resets the
/// flow, so each link starts with fresh reassembly, no credit and no credit mode.
///
/// Callbacks (worker CG): `onMessage`, `onDataSpace` and `onClientGone` run only from a
/// CoreBluetooth delegate callback on the manager's queue, or (`onDataSpace`) from the app's own
/// `negotiateCredit(sealed:)` or `receiveSealedCredit(_:)`, never from inside `send`, so a data
/// read is never delivered from inside a write; see `BLELinkCore`.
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
public final class ControlPeripheral: BLELinkCore {
    public var onAvailability: ((BluetoothAvailability) -> Void)?
    public var onClientSubscribed: ((UUID) -> Void)?
    /// The client is gone. Called at most once per client (each link of a central is a client),
    /// and never after `markClientLossReported()` for that client.
    public var onClientGone: ((UUID) -> Void)?

    private var manager: CBPeripheralManager!
    private var characteristics: [BLEChannel: CBMutableCharacteristic] = [:]
    private var client: CBCentral?
    private var subscribed: Set<BLEChannel> = []
    /// The app has declared the current client's control lost: no `onClientGone` for it, and
    /// nothing more is read from it. Queued control (a goodbye) still drains to it.
    private var clientLossReported = false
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
        super.init(clock: clock)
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

    override var isLinkOpen: Bool { client != nil && subscribed.count == BLEChannel.allCases.count }
    /// `updateValue` itself says when the transmit queue is full.
    override var canWrite: Bool { true }

    override func write(_ fragment: Data, on channel: BLEChannel) -> Bool {
        guard let client, let characteristic = characteristics[channel] else { return false }
        // false means the transmit queue is full; resume in peripheralManagerIsReady.
        return manager.updateValue(fragment, for: characteristic, onSubscribedCentrals: [client])
    }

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
    /// next client. The link is closed before the report (worker CG), so nothing queued there
    /// is written either, not even to the same central's next link when it subscribed again.
    private func dropClient() {
        subscribed = []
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
        if client != nil, subscribed.contains(channel) {
            // SECURITY.md gap 12 (worker CG): the held central subscribed again to a
            // characteristic it already had, so its old link is gone (the Mac never turns a
            // notification on twice on one link) and this is a new link whose unsubscribe iOS
            // has not reported, or never will. Give it the reset a fresh client gets, here at its
            // first subscription: the old link's loss is reported first (`onClientGone`, the
            // app's `controlLinkGone`), then the flow is reset, so whatever the old session
            // queued is discarded; the new link's `onClientSubscribed` (the app's
            // `beginControlSession`) follows once it holds both characteristics again. The Mac
            // writes nothing before both notifications are on, and CoreBluetooth delivers its
            // writes after these subscriptions on this queue, so none of the new link's fragments
            // reaches the old flow. A half-open link was never reported subscribed, so it is
            // reset without a report, as a fresh client would be.
            if isLinkOpen {
                dropClient()
                // The app stopped the gateway from inside `onClientGone`: the service is gone.
                guard characteristics[channel] != nil else { return }
            } else {
                subscribed = []
                resetFlow()
            }
        }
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
