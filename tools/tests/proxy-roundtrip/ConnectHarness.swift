// Exact production parser and TCP transfer methods compiled by test-linux.py.
// Unused service, DNS, and authorization surfaces fail closed; no listener.
import Foundation
import Glibc

// DNS plumbing required by production Session.close(). Any accidental dispatch
// from this loopback-only CONNECT test must fail rather than query a resolver.
private struct CellularDNSTicket {
    func cancel() { preconditionFailure("DNS not enabled") }
}

// PRODUCTION SOCKS WIRE TYPES

enum PassthroughProtocol { static let identifier = "fixture.connect" }
func ptPrivate(_ value: some Any) -> String { "<redacted>" }
enum DNSRedirect {
    static func applies(to address: SOCKS5.Address) -> Bool { preconditionFailure("DNS not enabled") }
}
private struct UDPPeer { func cancel() { preconditionFailure("UDP not enabled") } }

// Counters are not evidence of transfer; the Python client and independent
// socket origin compare bytes in both directions.
final class ByteCounter {
    func connectionOpened() {}
    func connectionClosed() {}
    func addRx(_ count: Int) {}
    func addTx(_ count: Int) {}
}

final class SOCKS5Server: @unchecked Sendable {
    struct Configuration {
        let maxSessions = 7, connectTimeout = 2
        let handshakeTimeout: TimeInterval = 3
        let logsDestinations = false, allowUDP = false
        // Fixture only. The downstream adapter allows only its owned address.
        let refuseLocalDestinations = false
    }
    let configuration = Configuration(), counter = ByteCounter()
    let queue = DispatchQueue(label: "fixture.connect.work", attributes: .concurrent)
    fileprivate let stateQueue = DispatchQueue(label: "fixture.connect.state")
    fileprivate var isRunning = true, sessions = [ObjectIdentifier: Session]()
    // Streams arrive through the paired transport fixture; as in Topspot, no
    // additional SOCKS user/password is configured inside that transport.
    let requiresAuth = false
    private let origin: FixtureOrigin
    init(_ origin: FixtureOrigin) { self.origin = origin }
    fileprivate func authenticate(user: String, password: String) -> Bool { preconditionFailure("unexpected credential path") }
    enum LocalDNSRoute { case cellularSystemDNS, refuse, inheritedRedirect, direct }
    func localDNSRoute(for address: SOCKS5.Address) -> LocalDNSRoute { preconditionFailure("DNS not enabled") }
    func noteLocalDNSRoute(available: Bool) { preconditionFailure("DNS not enabled") }
    fileprivate func dnsRedirectTarget(for address: SOCKS5.Address) -> NWEndpoint? { preconditionFailure("DNS not enabled") }
    fileprivate func remoteParameters(tcp: Bool) -> FixtureOrigin { precondition(tcp); return origin }
    // PRODUCTION REGISTRATION
}

private final class Session: @unchecked Sendable {
    // PRODUCTION SESSION FIELDS
    // PRODUCTION TCP METHODS
    private func startCellularDNSTCP() { preconditionFailure("DNS not enabled") }
    private func startUDPForwarding() { preconditionFailure("UDP not enabled") }
    // PRODUCTION DESCRIBE AND CLOSE
}
