#if canImport(CoreBluetooth)
import Foundation
import TopspotCore

/// The CoreBluetooth-independent half of a BLE link end, shared by `ControlCentral` (Mac) and
/// `ControlPeripheral` (iPhone): both own one `BLEFlowEndpoint` per link or client, and move
/// fragments through it the same way. Each adapter keeps its public API as thin forwarders to
/// this extension and supplies only the radio: whether the link is open, whether the radio can
/// take a write now, and the write itself. Everything runs on the adapter's queue.
///
/// Contracts the forwarders keep (B2.3, B2.4):
/// - `sealCredit` seals a credit grant's plaintext in the authenticated control session and
///   returns the sealed control message, or nil while there is no session (the grant stays
///   owed). It is called only under sealed credit, from inside `pump()`: it must seal and
///   return, and must not call back into the adapter.
/// - A flow violation (framing, credit or envelope) fails the flow and is reported through
///   `onProtocolError`; the app then ends the link.
/// - `onDataSpace` runs when buffered data may have drained or credit arrived, so a caller whose
///   `send(_:on: .data)` returned false can try again with the same bytes.
///
/// Status: P2.3 moved this out of both adapters unchanged in behaviour; like them it is not yet
/// compiled on an Apple SDK (docs/SIMPLIFY.md lists the risks).
protocol BLELinkCore: AnyObject {
    var flow: BLEFlowEndpoint { get set }
    var clock: () -> TimeInterval { get }
    var onMessage: ((BLEChannel, Data) -> Void)? { get }
    var onProtocolError: ((BLEFlowError) -> Void)? { get }
    var onDataSpace: (() -> Void)? { get }
    var sealCredit: ((Data) -> Data?)? { get }
    /// The link is ready for fragments: both notifications on (central) or both
    /// characteristics subscribed by the current client (peripheral).
    var isLinkOpen: Bool { get }
    /// The radio can take a write now, checked before each fragment is offered.
    var canWrite: Bool { get }
    /// Hands one fragment to the radio. False means it was not taken (a full transmit queue or a
    /// missing characteristic): the fragment stays queued and the pump stops until the next
    /// readiness callback. Dropping it would desynchronise reassembly and credit.
    func write(_ fragment: Data, on channel: BLEChannel) -> Bool
}

extension BLELinkCore {
    /// A fresh flow for a new link or client: the minimum write length until the radio reports
    /// its own, and no data credit before the peer is authenticated (B2.3).
    func resetFlow() {
        flow = BLEFlowEndpoint(configuration: flow.configuration,
                               maximumWriteLength: BLEFragmenter.minimumWriteLength,
                               creditMode: .awaitingAuthentication)
    }

    /// Runs a flow step and then offers the link whatever it queued.
    @discardableResult
    func pumping<T>(_ step: () throws -> T) rethrows -> T {
        let result = try step()
        pump()
        return result
    }

    /// Runs a flow step; a `BLEFlowError` (the flow is now failed) goes to `onProtocolError` and
    /// gives nil. `BLEFlowEndpoint` throws nothing else; anything else would also give nil.
    @discardableResult
    func reportingFailure<T>(_ step: () throws -> T) -> T? {
        do {
            return try step()
        } catch let failure as BLEFlowError {
            onProtocolError?(failure)
        } catch {}
        return nil
    }

    /// Queues a message: data as an all-or-nothing byte stream of flow-sized messages, control
    /// ahead of all data. False is backpressure (send buffer or control queue full).
    func linkSend(_ message: Data, on channel: BLEChannel) throws -> Bool {
        let queued: Bool
        switch channel {
        case .control: queued = try flow.sendControl(message)
        case .data: queued = try flow.enqueueDataStream(message, now: clock())
        }
        pump()
        return queued
    }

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
    func linkSendSealedControl(plaintextLength: Int, seal: () throws -> Data?) throws -> Bool {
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

    /// Fixes how credit grants travel once the peer's capability advert opened under the control
    /// session. Only the first call on a link or client counts.
    func linkNegotiateCredit(sealed: Bool) {
        guard reportingFailure({ try flow.negotiateCredit(sealed: sealed) }) != nil else { return }
        linkWritable()
    }

    /// A grant the control session opened (`BLECreditGrant.isGrant`).
    func linkReceiveSealedCredit(_ plaintext: Data) {
        guard case .creditGranted?? = reportingFailure({ try flow.receiveSealedGrant(plaintext) }) else { return }
        linkWritable()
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
        }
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
#endif
