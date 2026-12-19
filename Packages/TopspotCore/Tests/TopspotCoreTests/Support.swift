import Foundation
import XCTest
import TopspotCore

/// Deterministic jitter: always returns the same unit value.
struct FixedRandom: RandomSource {
    var value: Double
    mutating func nextUnit() -> Double { value }
}

/// SplitMix64 with a fixed seed, so every run feeds exactly the same inputs and a failure names
/// a reproducible iteration. Nothing here reads the system random source. Fuzzing, the
/// authenticated-flow harness and the soak world all draw from it.
struct SplitMix64: RandomSource {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A value in `0..<bound`, or 0 when the bound is not positive.
    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }

    /// A value in `0..<1` with 53 random bits.
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }

    mutating func nextUnit() -> Double { unit() }

    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
}

let phone = PeerID("phone-A")
let stranger = PeerID("not-paired")
let mac = PeerID("mac-A")
let allWireless: Set<TransportKind> = [.bluetooth, .peerWiFi]
let everything: Set<TransportKind> = [.bluetooth, .peerWiFi, .usb]

typealias Machine = SessionMachine<FixedRandom>

func makeMachine(mode: DataMode = .auto,
                 local: Set<TransportKind> = everything,
                 configuration: SessionConfiguration = SessionConfiguration()) -> Machine {
    Machine(pairedPeers: [phone], localTransports: local, mode: mode,
            configuration: configuration, random: FixedRandom(value: 0.5))
}

/// The Mac's session: the bare machine, or the coordinator that wraps one.
protocol SessionHandling {
    mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect]
}

extension SessionMachine: SessionHandling {}
extension TransportCoordinator: SessionHandling {}

extension SessionHandling {
    /// BLE power, the user's connect and the control link, before authentication. Returns the
    /// effects of the control link connecting.
    @discardableResult
    mutating func bringUpControl(_ peer: PeerID = phone, now: TimeInterval = 0) -> [SessionEffect] {
        _ = handle(.bluetoothChanged(.poweredOn), now: now)
        _ = handle(.userConnect(peer), now: now)
        return handle(.controlConnected(peer), now: now)
    }

    /// Drives the session through BLE power, control, authentication and the
    /// gateway's capability advert. Returns the effects of the last step.
    @discardableResult
    mutating func establishControl(peer: PeerID = phone,
                                   peerTransports: Set<TransportKind> = everything,
                                   now: TimeInterval = 0) -> [SessionEffect] {
        bringUpControl(peer, now: now)
        _ = handle(.peerAuthenticated(peer), now: now)
        _ = handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: now)
        return handle(.received(.capabilities(CapabilityAdvert(dataTransports: peerTransports))), now: now)
    }
}

/// `makeMachine` brought online: a cable first when `cable`, then control established and the
/// first proposal accepted with its path ready, all at t = 0.
func onlineMachine(mode: DataMode = .auto, local: Set<TransportKind> = everything,
                   configuration: SessionConfiguration = SessionConfiguration(), cable: Bool = false) -> Machine {
    var machine = makeMachine(mode: mode, local: local, configuration: configuration)
    if cable { _ = machine.handle(.usbAttachment(true), now: 0) }
    machine.establishControl()
    machine.acceptPendingAndReady()
    return machine
}

extension SessionMachine {
    /// Accepts the pending proposal and reports its data path ready.
    @discardableResult
    mutating func acceptPendingAndReady(now: TimeInterval = 0) -> [SessionEffect] {
        guard let proposal = pendingProposal else { return [] }
        _ = handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: now)
        return handle(.dataReady(proposal.transport), now: now)
    }
}

/// A coordinator on BLE in Auto with peer Wi-Fi available, driven by hand at t = 0: a BLE-only
/// session comes online on BLE, then the user selects Auto.
func coordinatorOnBluetoothInAuto(gatewayFeatures: ControlFeatures = .supported,
                                  file: StaticString = #filePath, line: UInt = #line) -> TransportCoordinator<FixedRandom> {
    var coordinator = TransportCoordinator(machine: makeMachine(mode: .bluetoothOnly), random: FixedRandom(value: 0.5))
    coordinator.bringUpControl()
    _ = coordinator.handle(.peerAuthenticated(phone), now: 0)
    _ = coordinator.handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: 0)
    _ = coordinator.handle(.received(.capabilities(CapabilityAdvert(dataTransports: allWireless,
                                                                    features: gatewayFeatures))), now: 0)
    if let proposal = coordinator.machine.pendingProposal {
        _ = coordinator.handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: 0)
        _ = coordinator.handle(.dataReady(proposal.transport), now: 0)
    }
    _ = coordinator.handle(.userSelectMode(.auto), now: 0)
    XCTAssertEqual(coordinator.status, .online(.bluetooth), file: file, line: line)
    return coordinator
}

func proposals(_ effects: [SessionEffect]) -> [ModeProposal] {
    effects.compactMap { effect in
        if case .send(.proposeMode(let proposal)) = effect { return proposal }
        return nil
    }
}

/// The time a client or gateway wake effect asks for, or nil for any other effect.
func sessionWake(_ effect: SessionEffect) -> TimeInterval? {
    if case .wake(let at) = effect { return at }
    return nil
}

func gatewayWake(_ effect: GatewayEffect) -> TimeInterval? {
    if case .wake(let at) = effect { return at }
    return nil
}

/// Every wake time among `effects`, in order.
func wakes(_ effects: [SessionEffect]) -> [TimeInterval] { effects.compactMap(sessionWake) }

/// Deterministic test bytes: byte `i` is `i * step + offset + seed * seedStep`, truncated.
func patternBytes(_ count: Int, seed: UInt8 = 0, step: Int = 31, offset: Int = 7, seedStep: Int = 13) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* step &+ offset &+ Int(seed) &* seedStep) })
}

/// Two plaintext-credit flow endpoints, the mode older peers still use.
func plaintextPair(_ configuration: BLEFlowConfiguration = BLEFlowConfiguration(),
                   writeLength: Int = 20) -> (BLEFlowEndpoint, BLEFlowEndpoint) {
    (BLEFlowEndpoint(configuration: configuration, maximumWriteLength: writeLength, creditMode: .plaintext),
     BLEFlowEndpoint(configuration: configuration, maximumWriteLength: writeLength, creditMode: .plaintext))
}

/// `plaintextPair` once each end's initial grant has reached the other, the second end's first.
func grantedPlaintextPair(_ configuration: BLEFlowConfiguration) throws -> (BLEFlowEndpoint, BLEFlowEndpoint) {
    var (sender, receiver) = plaintextPair(configuration)
    _ = try drain(&receiver, into: &sender, now: 0)
    _ = try drain(&sender, into: &receiver, now: 0)
    return (sender, receiver)
}

/// Writes every fragment `from` will offer into `to`, as a link that always has room.
func drain(_ from: inout BLEFlowEndpoint, into to: inout BLEFlowEndpoint, now: TimeInterval) throws -> [BLEFlowInbound] {
    var results: [BLEFlowInbound] = []
    var moved = 0
    while let fragment = from.nextFragment() {
        moved += 1
        guard moved < 100_000 else {
            XCTFail("drain did not finish")
            break
        }
        if let result = try to.receive(fragment, now: now) { results.append(result) }
    }
    return results
}

/// One exported trace line, encoded as `TraceRecorder.exportJSONLines` writes it.
func traceLine(_ t: Double, _ kind: String, _ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try! encoder.encode(TraceEntry(t: t, kind: kind, value: value))
    return String(decoding: data, as: UTF8.self)
}

func traceLines(_ items: [(Double, String, String)]) -> String {
    items.map { traceLine($0.0, $0.1, $0.2) }.joined(separator: "\n")
}

/// Simulated timers on a fake clock: each action fires at its time, earliest first and, at equal
/// times, in the order it was scheduled (SoakTests, WorkloadReplayTests).
struct TimerQueue<Action> {
    struct Entry {
        let time: TimeInterval
        let order: Int
        let action: Action
    }

    private var entries: [Entry] = []
    private var scheduled = 0

    mutating func schedule(at time: TimeInterval, _ action: Action) {
        scheduled += 1
        entries.append(Entry(time: time, order: scheduled, action: action))
    }

    func contains(where predicate: (Entry) throws -> Bool) rethrows -> Bool { try entries.contains(where: predicate) }

    /// Removes and returns the earliest entry due by `limit`, or nil when none is.
    mutating func next(notAfter limit: TimeInterval) -> Entry? {
        var best: Int?
        for (index, entry) in entries.enumerated() where entry.time <= limit {
            guard let current = best else {
                best = index
                continue
            }
            let other = entries[current]
            if entry.time < other.time || (entry.time == other.time && entry.order < other.order) {
                best = index
            }
        }
        return best.map { entries.remove(at: $0) }
    }
}

/// Driver adapters that record what the driver asked of the links, and a scheduler that holds
/// wakes until a test runs the clock forward (SessionDriverTests, RecoverySettingsTests).
final class FakeControl: ControlLinkAdapter {
    var log: [String] = []
    var sent: [ControlMessage] = []
    var accepting = true
    func connectControl(to peer: PeerID) { log.append("connect \(peer)") }
    func authenticate(_ peer: PeerID) { log.append("authenticate \(peer)") }
    func disconnectControl() { log.append("disconnect") }
    func sendControl(_ bytes: Data) -> Bool {
        guard accepting else { return false }
        sent.append(try! ControlCodec.decode(bytes))
        return true
    }
}

final class FakeData: DataPathAdapter {
    var log: [String] = []
    func openData(_ kind: TransportKind) { log.append("open \(kind.rawValue)") }
    func closeData(_ kind: TransportKind) { log.append("close \(kind.rawValue)") }
}

final class FakeScheduler: WakeScheduler {
    var pending: [(TimeInterval, () -> Void)] = []
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) { pending.append((time, fire)) }
    /// Fires everything due by `time`, in time order.
    func run(until time: TimeInterval, setClock: (TimeInterval) -> Void) {
        while let index = pending.indices.filter({ pending[$0].0 <= time }).min(by: { pending[$0].0 < pending[$1].0 }) {
            let (at, fire) = pending.remove(at: index)
            setClock(at)
            fire()
        }
        setClock(time)
    }
}
