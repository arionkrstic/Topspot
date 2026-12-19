import Foundation

/// Carries BLE control bytes for the driver. Implemented by the CoreBluetooth adapter
/// (through the authenticated session layer once S1 lands).
public protocol ControlLinkAdapter: AnyObject {
    func connectControl(to peer: PeerID)
    func authenticate(_ peer: PeerID)
    func disconnectControl()
    /// Returns false when the link refuses more bytes (backpressure or not connected).
    func sendControl(_ bytes: Data) -> Bool
}

/// Opens and closes data paths. Opening is only ever requested after agreement.
public protocol DataPathAdapter: AnyObject {
    func openData(_ kind: TransportKind)
    func closeData(_ kind: TransportKind)
}

/// Delivers a single callback at a monotonic time. Later requests may supersede earlier ones.
public protocol WakeScheduler: AnyObject {
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void)
}

/// Runs a `SessionMachine` against real adapters: encodes control messages, decodes
/// incoming ones, schedules wakes and reports status changes. Single-threaded: call it
/// from one serial queue.
public final class SessionDriver<Random: RandomSource> {
    public private(set) var machine: SessionMachine<Random>
    public var onStatus: ((SessionStatus) -> Void)?
    private let control: ControlLinkAdapter
    private let data: DataPathAdapter
    private let scheduler: WakeScheduler
    private let clock: () -> TimeInterval
    private var lastStatus: SessionStatus?

    public init(machine: SessionMachine<Random>, control: ControlLinkAdapter, data: DataPathAdapter,
                scheduler: WakeScheduler, clock: @escaping () -> TimeInterval) {
        self.machine = machine
        self.control = control
        self.data = data
        self.scheduler = scheduler
        self.clock = clock
    }

    public var status: SessionStatus { machine.status }

    public func post(_ event: SessionEvent) {
        let effects = machine.handle(event, now: clock())
        perform(effects)
        publishStatus()
    }

    /// Bytes from the control channel. Malformed or unsupported input ends the control
    /// link rather than being guessed at.
    public func receiveControl(_ bytes: Data) {
        do {
            post(.received(try ControlCodec.decode(bytes)))
        } catch {
            control.disconnectControl()
            post(.controlLost)
        }
    }

    private func perform(_ effects: [SessionEffect]) {
        for effect in effects {
            switch effect {
            case .connectControl(let peer):
                control.connectControl(to: peer)
            case .authenticate(let peer):
                control.authenticate(peer)
            case .send(let message):
                guard let bytes = try? ControlCodec.encode(message), control.sendControl(bytes) else {
                    // A control message that cannot be sent leaves the peer out of step: treat as loss.
                    control.disconnectControl()
                    perform(machine.handle(.controlLost, now: clock()))
                    return
                }
            case .openData(let kind):
                data.openData(kind)
            case .closeData(let kind):
                data.closeData(kind)
            case .disconnectControl:
                control.disconnectControl()
            case .wake(let time):
                scheduler.schedule(at: time) { [weak self] in self?.post(.tick) }
            }
        }
    }

    private func publishStatus() {
        let current = machine.status
        guard current != lastStatus else { return }
        lastStatus = current
        onStatus?(current)
    }
}
