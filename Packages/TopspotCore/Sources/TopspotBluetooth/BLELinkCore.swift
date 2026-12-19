import Foundation
import TopspotCore

/// The CoreBluetooth-independent half of a BLE link end, the base class of `ControlCentral` (Mac)
/// and `ControlPeripheral` (iPhone): one `BLEFlowEndpoint` per link or client, the flow API both
/// publish, and the pump that moves fragments through it. Each subclass supplies only the radio:
/// whether the link is open, whether the radio can take a write now, and the write itself.
/// Everything runs on the adapter's queue.
///
/// Contracts (B2.3, B2.4):
/// - `sealCredit` seals a credit grant's plaintext in the authenticated control session and
///   returns the sealed control message, or nil while there is no session (the grant stays
///   owed). It is called only under sealed credit, from inside `pump()`: it must seal and
///   return, and must not call back into the adapter.
/// - A flow violation (framing, credit or envelope) fails the flow and is reported through
///   `onProtocolError`; the app then ends the link.
/// - `onDataSpace` runs when buffered data may have drained or credit arrived, so a caller whose
///   `send(_:on: .data)` returned false can try again with the same bytes.
/// - Credit: each link or client starts in `BLECreditMode.awaitingAuthentication`, so no data
///   credit moves before the app has authenticated the peer. The app then calls
///   `negotiateCredit(sealed:)` from the peer's capability advert, seals the grants this end owes
///   through `sealCredit`, and passes opened grants to `receiveSealedCredit(_:)`.
/// - Re-entry (worker CG, SECURITY.md fast receive path review): `send`, `sendSealedControl`
///   and the data-boundary calls run only `pump()`, which can call back `sealCredit` and
///   `onProtocolError`, never `onMessage` or `onDataSpace`. Received fragments come only from
///   the adapters' CoreBluetooth delegate callbacks, which CoreBluetooth dispatches onto the
///   adapter's serial queue, never from inside `updateValue` or `writeValue`; so a data message
///   is never delivered from inside a `send` (`BluetoothDataChannel`'s `write`), and no read
///   needs queuing. `negotiateCredit(sealed:)` and `receiveSealedCredit(_:)` call `onDataSpace`
///   synchronously (a write, not a read). Keep it that way: a change that delivers received data
///   from `pump()` or `send` must defer that delivery to the next turn of the queue, in order.
///
/// Status: P2.3 moved this out of both adapters as a protocol; worker BC made it their base class
/// so the public flow API is written once. Not yet compiled on an Apple SDK (docs/SIMPLIFY.md).
public class BLELinkCore: NSObject {
    public var onMessage: ((BLEChannel, Data) -> Void)?
    /// Framing, credit or envelope violation. The flow is failed; end the link (the Mac
    /// disconnects, the iPhone drops the client).
    public var onProtocolError: ((BLEFlowError) -> Void)?
    /// Buffered data may have drained or credit arrived: retry a refused `send(_:on: .data)`.
    public var onDataSpace: (() -> Void)?
    /// Seals a grant's plaintext in the control session, or nil while there is none. Called only
    /// under sealed credit, from inside the write pump: it must seal and return, and must not
    /// call back into this adapter.
    public var sealCredit: ((Data) -> Data?)?

    var flow = BLEFlowEndpoint(maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval) {
        self.clock = clock
        super.init()
    }

    // MARK: Radio, overridden by each adapter

    /// The link is ready for fragments: both notifications on (central) or both
    /// characteristics subscribed by the current client (peripheral).
    var isLinkOpen: Bool { false }
    /// The radio can take a write now, checked before each fragment is offered.
    var canWrite: Bool { false }
    /// Hands one fragment to the radio. False means it was not taken (a full transmit queue or a
    /// missing characteristic): the fragment stays queued and the pump stops until the next
    /// readiness callback. Dropping it would desynchronise reassembly and credit.
    func write(_ fragment: Data, on channel: BLEChannel) -> Bool { false }

    // MARK: Public flow API

    /// Queues a message: data as a byte stream split into flow-sized messages, all or nothing;
    /// control ahead of all data. False is backpressure (send buffer or control queue full). A
    /// control message sealed before this call should check `canQueueControl(byteCount:)` first,
    /// or go through `sendSealedControl`.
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

    /// Whether `send(_:on: .control)` would queue a `byteCount`-byte control message now; for a
    /// sealed one pass `BLESealedControl.sealedLength(plaintextLength:)` (plaintext + 1 + 16).
    /// Exact and cheap; holds until something is queued or the write length changes, both only
    /// on this adapter's queue.
    public func canQueueControl(byteCount: Int) -> Bool { flow.canQueueControl(byteCount: byteCount) }

    /// Checks room, seals and queues one control message with nothing in between, so no Noise
    /// nonce is ever spent on a message the queue refuses. Room is reserved for
    /// `BLESealedControl.sealedLength(plaintextLength:)` bytes. Returns false, without calling
    /// `seal`, when the control queue lacks room (backpressure, nothing spent: not control loss),
    /// and false when `seal` returns nil (nothing sealed). Throws `controlMessageTooLarge` before
    /// sealing if the message can never fit, rethrows `seal`'s error, and throws
    /// `sealedControlTooLarge` or `sealedControlNotQueued` if the sealed message could not be
    /// queued after sealing: then a nonce was spent and control is lost. `seal` runs outside the
    /// flow access (unlike `BLEFlowEndpoint.sendSealedControl`) and may store the session it
    /// advanced; it must not call back into the adapter. After queuing, the pump may seal an owed
    /// credit grant through `sealCredit`, which sees the session `seal` stored.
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

    /// Drops data not yet released to the radio and returns its size
    /// (`BLEFlowEndpoint.cancelPendingData()`). A message already being sent finishes, so the
    /// peer's reassembly and both credit counts stay whole: for a data session that ends with no
    /// agreed boundary; the peer app drops the finished message its own session refuses.
    @discardableResult
    public func cancelPendingData() -> Int { pumping { flow.cancelPendingData() } }

    /// Cuts this end's data stream at an agreed boundary (`BLEFlowEndpoint.cutPendingData()`):
    /// unsent data is dropped, a part-sent message included, and its credit refunded; control is
    /// untouched. Call it just before queuing the control message that marks the boundary; the
    /// peer must call `discardInboundData()` when it reads that message, or a part-sent message
    /// fails its flow (fail closed). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func cutPendingData() -> BLEDataCut { pumping { flow.cutPendingData() } }

    /// At the peer's boundary control message, before any later data fragment is read: drops a
    /// partly received data message and unread data, returning their credit
    /// (`BLEFlowEndpoint.discardInboundData()`). May seal an owed grant through `sealCredit`.
    @discardableResult
    public func discardInboundData() -> Int { pumping { flow.discardInboundData() } }

    public var queuedDataBytes: Int { flow.metrics(now: clock()).queuedDataBytes }

    /// Queue, credit and traffic figures for the demand policy.
    public var flowMetrics: BLEFlowMetrics { flow.metrics(now: clock()) }

    /// How this link's credit grants travel; `awaitingAuthentication` until negotiated.
    public var creditMode: BLECreditMode { flow.creditMode }

    /// Call once the peer's capability advert has opened under the control session: `sealed` if
    /// it advertised `ControlFeatures.sealedCredit`. Only the first call on a link or client
    /// counts. A violation fails the flow and is reported through `onProtocolError`.
    public func negotiateCredit(sealed: Bool) {
        guard reportingFailure({ try flow.negotiateCredit(sealed: sealed) }) != nil else { return }
        linkWritable()
    }

    /// A grant the control session opened (`BLECreditGrant.isGrant`). A violation fails the
    /// flow and is reported through `onProtocolError`.
    public func receiveSealedCredit(_ plaintext: Data) {
        guard case .creditGranted?? = reportingFailure({ try flow.receiveSealedGrant(plaintext) }) else { return }
        linkWritable()
    }

    // MARK: For the adapters

    /// A fresh flow for a new link or client: the minimum write length until the radio reports
    /// its own, and no data credit before the peer is authenticated (B2.3).
    func resetFlow() {
        flow = BLEFlowEndpoint(configuration: flow.configuration,
                               maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    }

    /// One fragment written by the peer to the characteristic of `expected`. A fragment whose
    /// channel bits disagree with its characteristic is reported and dropped.
    func linkReceive(_ fragment: Data, on expected: BLEChannel) {
        if let flags = fragment.first, flags & 0x3F != expected.rawValue {
            onProtocolError?(.framing(.unknownChannel(flags & 0x3F)))
            return
        }
        switch reportingFailure({ try flow.receive(fragment, now: clock()) }) {
        case .control(let message)??: onMessage?(.control, message)
        case .dataAvailable??: deliverData()
        case .creditGranted??: linkWritable()
        default: break
        }
    }

    /// Credit arrived or the radio drained: offer the link more fragments, then tell the app.
    func linkWritable() {
        pump()
        onDataSpace?()
    }

    /// Writes fragments while the link is open and the radio takes them, control first. Under
    /// sealed credit, first seals the grant this end owes and queues it ahead of data.
    func pump() {
        guard isLinkOpen else { return }
        stageSealedGrant()
        // A sealed grant that failed to queue reports the failure, and the app may end the link.
        guard isLinkOpen else { return }
        while canWrite, let fragment = flow.peekFragment() {
            // Both characteristics accept writes without response; control order and integrity
            // are checked by the authenticated layer above.
            guard let channel = BLEChannel(rawValue: fragment[fragment.startIndex] & 0x3F),
                  write(fragment, on: channel) else { return }
            flow.commitFragment(fragment)
            // Room for a previously deferred grant can appear during this drain. A radio
            // that accepts the entire backlog owes no further readiness callback. Retry
            // after control writes, the only fragments that free control-queue space.
            if channel == .control {
                stageSealedGrant()
                guard isLinkOpen else { return }
            }
        }
    }

    /// Runs a flow step and then offers the link whatever it queued.
    private func pumping<T>(_ step: () throws -> T) rethrows -> T {
        let result = try step()
        pump()
        return result
    }

    /// Runs a flow step; a `BLEFlowError` (the flow is now failed) goes to `onProtocolError` and
    /// gives nil. `BLEFlowEndpoint` throws nothing else; anything else would also give nil.
    @discardableResult
    private func reportingFailure<T>(_ step: () throws -> T) -> T? {
        do {
            return try step()
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
        } catch {}
        return nil
    }

    /// The endpoint reserved room first, so a sealed grant is never dropped after it spent a
    /// control-session nonce; if queuing still fails the flow is failed and reported.
    private func stageSealedGrant() {
        guard let grant = flow.sealedGrantDue(), let sealed = sealCredit?(grant.encoded()) else { return }
        reportingFailure { try flow.queueSealedGrant(grant, sealed: sealed) }
    }

    /// Hands every received data message up; reading returns credit, sent by `pump`.
    private func deliverData() {
        while let message = flow.readData() { onMessage?(.data, message) }
        pump()
    }
}
