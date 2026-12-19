import Foundation
import TopspotCore

/// Deterministic jitter: always returns the same unit value.
struct FixedRandom: RandomSource {
    var value: Double
    mutating func nextUnit() -> Double { value }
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
