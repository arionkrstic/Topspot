import XCTest
@testable import EthernetCandidate

final class SessionGateTests: XCTestCase {
    typealias G = EthernetSessionGate
    private let id = UUID()
    private let relay = G.RelayLease(generation: UUID(), underlay: .peerWiFi)
    private func eligible(supported: Bool = true, signed: Bool = true, translated: Bool = true,
                          owned: Bool = true, consent: Bool = true, compatible: Bool = true,
                          oldIdle: Bool = true) -> G.Eligibility {
        .init(supportedMacIngress: supported, signedEntitledHostAndProvider: signed,
              macLocalTranslationReady: translated, authenticatedSocketRelay: owned ? relay : nil,
              localNetworkConsent: consent, compatibleRouteAndDNSPolicy: compatible, legacyRoutingIdle: oldIdle)
    }
    private func ready(_ gate: inout G, _ s: G.Session, returned: Bool = true, flow: Bool = true) -> G.Command {
        gate.serviceReady(s, observedRelay: relay, macLocalFrameReturned: returned, ordinarySOCKSFlowObserved: flow)
    }
    private func start(_ gate: inout G) throws -> G.Session {
        let command = gate.connect(configurationID: id, eligibility: eligible())
        let s = try XCTUnwrap(gate.session)
        XCTAssertEqual(command, .startProvider(s))
        return s
    }
    func testEveryPrerequisiteBlocksBeforeMutation() {
        let matrix: [(G.Eligibility, G.Refusal)] = [
            (eligible(supported: false), .unsupportedMacIngress), (eligible(signed: false), .wrongDeployment),
            (eligible(translated: false), .noMacTranslator), (eligible(owned: false), .noOwnedRelay),
            (eligible(consent: false), .consent), (eligible(compatible: false), .conflictingSettings),
            (eligible(oldIdle: false), .oldRouterActive)]
        for (input, refusal) in matrix {
            var gate = G()
            XCTAssertEqual(gate.connect(configurationID: id, eligibility: input), .refused(refusal))
            XCTAssertEqual(gate.phase, .idle); XCTAssertNil(gate.session)
        }
    }
    func testNoProofFromServiceOrDNSAlone() throws {
        var gate = G(); let s = try start(&gate)
        XCTAssertEqual(gate.internet(s, bytesMatch: true, macPathMatches: true, phoneCellularMatches: true), .none)
        XCTAssertEqual(gate.phase, .activating)
        XCTAssertEqual(ready(&gate, s), .checkSystemDNS(s))
        XCTAssertEqual(gate.phase, .checkingSystemDNS)
        XCTAssertEqual(gate.systemDNS(s, observedOnIntendedPath: true), .checkControlledObject(s))
        XCTAssertEqual(gate.phase, .checkingInternet)
        XCTAssertEqual(gate.internet(s, bytesMatch: true, macPathMatches: true, phoneCellularMatches: true), .none)
        XCTAssertEqual(gate.phase, .verified)
        XCTAssertEqual(gate.stop(s), .stopOwnedProvider(s)); XCTAssertEqual(gate.phase, .restoring)
    }
    func testDNSAndLinkFailuresRollback() throws {
        var gate = G(); let s = try start(&gate)
        XCTAssertEqual(ready(&gate, s, returned: false), .stopOwnedProvider(s))
        gate.restoration(s, providerStopped: true, ownedSettingsGone: true, foreignSettingsIntact: true)
        let next = try start(&gate)
        XCTAssertEqual(ready(&gate, next), .checkSystemDNS(next))
        XCTAssertEqual(gate.systemDNS(next, observedOnIntendedPath: false), .stopOwnedProvider(next))
    }
    func testNoFrameProofFromUnattributedOrChangedSocketRelay() throws {
        for observed in [
            G.RelayLease(generation: UUID(), underlay: relay.underlay),
            G.RelayLease(generation: relay.generation, underlay: .usb)
        ] {
            var gate = G(); let s = try start(&gate)
            XCTAssertEqual(gate.serviceReady(s, observedRelay: observed,
                                             macLocalFrameReturned: true, ordinarySOCKSFlowObserved: true),
                           .stopOwnedProvider(s))
        }
        var gate = G(); let s = try start(&gate)
        XCTAssertEqual(ready(&gate, s, flow: false), .stopOwnedProvider(s))
    }
    func testChangedOrLostUnderlayStopsOwnedAttemptWithoutTouchingOtherGenerations() throws {
        var gate = G(); let s = try start(&gate)
        XCTAssertEqual(gate.relayChanged(s, observedRelay: relay), .none)
        XCTAssertEqual(ready(&gate, s), .checkSystemDNS(s))
        XCTAssertEqual(gate.relayChanged(s, observedRelay: nil), .stopOwnedProvider(s))
        XCTAssertEqual(gate.relayChanged(s, observedRelay: nil), .none)
        gate.restoration(s, providerStopped: true, ownedSettingsGone: true, foreignSettingsIntact: true)
        let next = try start(&gate)
        XCTAssertEqual(gate.relayChanged(s, observedRelay: nil), .none)
        XCTAssertEqual(gate.session, next)
    }
    func testWrongPathOrBytesRollBack() throws {
        for evidence in [(false,true,true), (true,false,true), (true,true,false)] {
            var gate = G(); let s = try start(&gate)
            _ = ready(&gate, s)
            _ = gate.systemDNS(s, observedOnIntendedPath: true)
            XCTAssertEqual(gate.internet(s, bytesMatch: evidence.0, macPathMatches: evidence.1, phoneCellularMatches: evidence.2), .stopOwnedProvider(s))
            XCTAssertEqual(gate.phase, .restoring)
        }
    }
    func testEarlyCancelDoesNotReleaseOwnershipOnLateCallbacks() throws {
        var gate = G(); let s = try start(&gate)
        XCTAssertEqual(gate.stop(s), .stopOwnedProvider(s))
        XCTAssertEqual(gate.stop(s), .none)
        XCTAssertEqual(ready(&gate, s), .none)
        for state in [(false,true,true), (true,false,true), (true,true,false)] {
            gate.restoration(s, providerStopped: state.0, ownedSettingsGone: state.1, foreignSettingsIntact: state.2)
            XCTAssertEqual(gate.phase, .restoring)
            XCTAssertEqual(gate.connect(configurationID: id, eligibility: eligible()), .refused(.busy))
        }
        gate.restoration(s, providerStopped: true, ownedSettingsGone: true, foreignSettingsIntact: true)
        let next = try start(&gate); XCTAssertNotEqual(s.generation, next.generation)
        XCTAssertEqual(ready(&gate, s), .none)
        XCTAssertEqual(gate.stop(s), .none)
        gate.restoration(s, providerStopped: true, ownedSettingsGone: true, foreignSettingsIntact: true)
        XCTAssertEqual(gate.phase, .activating); XCTAssertEqual(gate.session, next)
    }
}
