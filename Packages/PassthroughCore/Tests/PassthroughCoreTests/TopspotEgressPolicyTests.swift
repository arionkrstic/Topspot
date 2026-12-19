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
}
