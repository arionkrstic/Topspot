import Foundation
import XCTest
import TopspotCore

/// Deterministic jitter: always returns the same unit value.
struct FixedRandom: RandomSource {
    var value: Double
    mutating func nextUnit() -> Double { value }
}

/// SplitMix64 with a fixed seed, so every run feeds exactly the same inputs and a failure names
/// a reproducible iteration. Nothing here reads the system random source.
struct SplitMix64 {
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
}

let phone = PeerID("phone-A")
let stranger = PeerID("not-paired")
let allWireless: Set<TransportKind> = [.bluetooth, .peerWiFi]
let everything: Set<TransportKind> = [.bluetooth, .peerWiFi, .usb]

typealias Machine = SessionMachine<FixedRandom>

func makeMachine(mode: DataMode = .auto,
                 local: Set<TransportKind> = everything,
                 configuration: SessionConfiguration = SessionConfiguration()) -> Machine {
    Machine(pairedPeers: [phone], localTransports: local, mode: mode,
            configuration: configuration, random: FixedRandom(value: 0.5))
}

extension SessionMachine {
    /// Drives a real machine through BLE power, control, authentication and the
    /// gateway's capability advert. Returns the effects of the last step.
    @discardableResult
    mutating func establishControl(peer: PeerID = phone,
                                   peerTransports: Set<TransportKind> = everything,
                                   now: TimeInterval = 0) -> [SessionEffect] {
        _ = handle(.bluetoothChanged(.poweredOn), now: now)
        _ = handle(.userConnect(peer), now: now)
        _ = handle(.controlConnected(peer), now: now)
        _ = handle(.peerAuthenticated(peer), now: now)
        _ = handle(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))), now: now)
        return handle(.received(.capabilities(CapabilityAdvert(dataTransports: peerTransports))), now: now)
    }

    /// Accepts the pending proposal and reports its data path ready.
    @discardableResult
    mutating func acceptPendingAndReady(now: TimeInterval = 0) -> [SessionEffect] {
        guard let proposal = pendingProposal else { return [] }
        _ = handle(.received(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))), now: now)
        return handle(.dataReady(proposal.transport), now: now)
    }
}

func proposals(_ effects: [SessionEffect]) -> [ModeProposal] {
    effects.compactMap { effect in
        if case .send(.proposeMode(let proposal)) = effect { return proposal }
        return nil
    }
}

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
