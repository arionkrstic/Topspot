import Foundation
import Network
import XCTest
@testable import PassthroughCore

/// Inspects the real parameter factory and DNS responses in-process; no socket
/// is opened. Actual DNS routing and cellular loss still need the W1 device run.
final class TopspotEgressPolicyTests: XCTestCase {
    func testStrictCellularAppliesToBothTransportsWithoutConsultingDiagnosticPin() {
        var config = SOCKS5Server.Configuration()
        config.strictCellular = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return nil
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
            XCTAssertTrue(parameters.preferNoProxies)
        }
    }

    func testInheritedDefaultsStillConsultDiagnosticPinForBothTransports() {
        let server = SOCKS5Server(configuration: .init(), authenticator: nil)
        var calls = 0
        for tcp in [true, false] {
            _ = server.remoteParameters(tcp: tcp) {
                calls += 1
                return nil
            }
        }
        XCTAssertEqual(calls, 2)
    }

    func testMissingDeviceResolverIsSeparateFromInheritedFallback() {
        XCTAssertNil(DNSRedirect.deviceServer(from: []))
        XCTAssertNil(DNSRedirect.deviceServer(from: ["::1", "0.0.0.0"]))
        XCTAssertEqual(DNSRedirect.server(from: []), DNSRedirect.fallback)
        let fixture = "192.0.2.53"
        XCTAssertEqual(DNSRedirect.deviceServer(from: ["127.0.0.1", fixture]), fixture)
    }

    func testRefusalKeepsTransactionAndQuestionButNotAdditionalRecords() {
        // "w1.invalid", type A / class IN; empty EDNS0 record.
        let question: [UInt8] = [2, 119, 49, 7] + Array("invalid".utf8) + [0, 0, 1, 0, 1]
        let additional: [UInt8] = [0, 0, 41, 4, 208, 0, 0, 0, 0, 0, 0]
        for rd: UInt8 in [0, 1] {
            let query: [UInt8] = [0x12, 0x34, rd, 0, 0, 1, 0, 0, 0, 0, 0, 1]
            let response: [UInt8] = [0x12, 0x34, 0x80 | rd, 0x05, 0, 1, 0, 0, 0, 0, 0, 0]
            XCTAssertEqual(DNSRedirect.refusal(for: Data(query + question + additional)),
                           Data(response + question))
        }
    }

    func testStrictCellularMonitorStateClearsOnLossAbsentStopAndIgnoresStaleCallbacks() {
        var state = StrictCellularMonitorState<String>()
        XCTAssertEqual(state.generation, 0)
        XCTAssertNil(state.interface)

        let gen1 = state.begin()
        XCTAssertEqual(gen1, 1)
        XCTAssertNil(state.interface)

        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertEqual(state.interface, "pdp_ip0")

        // A new concrete cellular interface replaces the prior one.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip1"))
        XCTAssertEqual(state.interface, "pdp_ip1")

        // Satisfied path without a cellular interface clears the prior pin.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: nil))
        XCTAssertNil(state.interface)

        // Path loss clears the interface even if one was reported.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertTrue(state.update(generation: gen1, satisfied: false, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)

        // Stop clears the interface and rejects stale callbacks from the stopped monitor.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        state.clear()
        XCTAssertNil(state.interface)
        XCTAssertGreaterThan(state.generation, gen1)
        XCTAssertFalse(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)

        // Restart advances the generation; stale callbacks cannot overwrite or clear it.
        let gen2 = state.begin()
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertFalse(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)
        XCTAssertTrue(state.update(generation: gen2, satisfied: true, cellularInterface: "pdp_ip2"))
        XCTAssertFalse(state.update(generation: gen1, satisfied: false, cellularInterface: nil))
        XCTAssertEqual(state.interface, "pdp_ip2")
    }

    func testStrictCellularConstraintSetsInterfaceOrTypeNeverBoth() throws {
        for tcp in [true, false] {
            let fallback = tcp ? NWParameters.tcp : NWParameters.udp
            SOCKS5Server.applyCellularConstraint(interface: nil, to: fallback)
            XCTAssertEqual(fallback.requiredInterfaceType, .cellular)
            XCTAssertNil(fallback.requiredInterface)
        }

        // Uses loopback only to inspect NWParameters' mutually exclusive properties
        // on Macs without cellular; non-cellular filtering is tested separately below.
        guard let interface = Self.availableLoopbackInterface() else {
            throw XCTSkip("No loopback interface available to verify NWParameters constraint")
        }
        for tcp in [true, false] {
            let pinned = tcp ? NWParameters.tcp : NWParameters.udp
            SOCKS5Server.applyCellularConstraint(interface: interface, to: pinned)
            XCTAssertEqual(pinned.requiredInterface, interface)
            XCTAssertEqual(pinned.requiredInterfaceType, .other)
        }
    }

    func testStrictCellularRejectsNonCellularInterfaceAndStopInvalidatesGeneration() throws {
        guard let interface = Self.availableLoopbackInterface() else {
            throw XCTSkip("No loopback interface available")
        }
        var config = SOCKS5Server.Configuration()
        config.listens = false
        config.strictCellular = true
        config.cellularOnly = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)

        XCTAssertTrue(server.recordCellularPath(
            satisfied: true,
            supportsIPv6: true,
            availableInterfaces: [interface],
            generation: server.currentCellularMonitorGeneration
        ))
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return interface
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
            XCTAssertTrue(parameters.preferNoProxies)
        }

        try server.start()
        let activeGeneration = server.currentCellularMonitorGeneration
        XCTAssertGreaterThan(activeGeneration, 0)
        server.stop()
        XCTAssertGreaterThan(server.currentCellularMonitorGeneration, activeGeneration)
        XCTAssertFalse(server.recordCellularPath(
            satisfied: true,
            supportsIPv6: true,
            availableInterfaces: [interface],
            generation: activeGeneration
        ))
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return interface
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
        }
    }

    func testUpstreamCellularOnlyKeepsRequiredInterfaceTypeSemantics() {
        var config = SOCKS5Server.Configuration()
        config.cellularOnly = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)
        var calls = 0
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                calls += 1
                return nil
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
        }
        XCTAssertEqual(calls, 2)
    }

    private static func availableLoopbackInterface() -> NWInterface? {
        let found = Locked<NWInterface?>(nil)
        let signaled = Locked(false)
        let sem = DispatchSemaphore(value: 0)
        let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied,
                  let iface = path.availableInterfaces.first(where: { $0.type == .loopback }),
                  !signaled.exchange(true) else { return }
            found.set(iface)
            sem.signal()
        }
        monitor.start(queue: DispatchQueue(label: "topspot.egress.test.loopback"))
        _ = sem.wait(timeout: .now() + 2)
        monitor.cancel()
        return found.get()
    }
}
