import Foundation
import XCTest
import TopspotCore

/// Targets and values shared by the route journal tests.
private enum RJ {
    static let lowHalf = JournalTarget.route(family: .ipv4, destination: "0.0.0.0/1")
    static let highHalf = JournalTarget.route(family: .ipv4, destination: "128.0.0.0/1")
    static let v6Low = JournalTarget.route(family: .ipv6, destination: "::/1")
    static let v4Default = JournalTarget.route(family: .ipv4, destination: "default")
    static let v6Default = JournalTarget.route(family: .ipv6, destination: "default")
    static let dns = JournalTarget.dnsResolvers(service: "com.example.topspot.tunnel")
    static let wifiDNS = JournalTarget.dnsResolvers(service: "8A1C3E52-6F0B-4D7A-9C11-2B5E0F4D9A77")
    static let socks = JournalTarget.proxy(service: "8A1C3E52-6F0B-4D7A-9C11-2B5E0F4D9A77", kind: .socks)

    static let utun = JournalValue.route(JournalRoute(interface: "utun7"))
    static let v6Reject = JournalValue.route(JournalRoute(gateway: "::1", reject: true))
    static let topspotDNS = JournalValue.resolvers(["1.1.1.1", "1.0.0.1"])
    static let routerDNS = JournalValue.resolvers(["192.168.1.1"])
    static let userDNS = JournalValue.resolvers(["9.9.9.9"])
    static let loopbackSOCKS = JournalValue.proxy(JournalProxy(enabled: true, host: "127.0.0.1", port: 17890))
    static let noSOCKS = JournalValue.proxy(JournalProxy(enabled: false, host: "", port: 0))
}

/// The system as the adapter would see it: a value per target, changed only
/// through the journal (write-ahead) or by "someone else".
private struct FakeNetwork {
    var values: [JournalTarget: JournalValue] = [:]

    var observed: ObservedNetworkState { ObservedNetworkState(values: values) }

    /// Topspot's change: recorded first, then made.
    mutating func change(_ target: JournalTarget, to value: JournalValue?, in journal: inout RouteJournal) throws {
        try journal.record(target, prior: values[target], applied: value)
        values[target] = value
    }

    /// Executes a plan with compare and set; returns the targets whose step failed.
    mutating func execute(_ plan: RestorePlan) -> Set<JournalTarget> {
        var failed = Set<JournalTarget>()
        for step in plan.steps {
            guard values[step.target] == step.expectedCurrent else {
                failed.insert(step.target)
                continue
            }
            values[step.target] = step.restoreTo
        }
        return failed
    }
}

final class RouteJournalTests: XCTestCase {
    /// A tunnel bring-up like the inherited TunnelEngine's: /1 halves into the
    /// utun, IPv6 half, published DNS, plus a system SOCKS proxy setting.
    private func connected(policy: FailurePolicy = .restoreOrdinaryNetworking) throws -> (FakeNetwork, RouteJournal) {
        var network = FakeNetwork(values: [RJ.wifiDNS: RJ.routerDNS, RJ.socks: RJ.noSOCKS])
        var journal = RouteJournal(policy: policy)
        try network.change(RJ.lowHalf, to: RJ.utun, in: &journal)
        try network.change(RJ.highHalf, to: RJ.utun, in: &journal)
        try network.change(RJ.v6Low, to: RJ.utun, in: &journal)
        try network.change(RJ.dns, to: RJ.topspotDNS, in: &journal)
        try network.change(RJ.socks, to: RJ.loopbackSOCKS, in: &journal)
        return (network, journal)
    }

    func testOwnedChangesRestoreInReverseOrder() throws {
        var (network, journal) = try connected()
        XCTAssertEqual(journal.entries.map(\.sequence), [1, 2, 3, 4, 5])
        XCTAssertEqual(journal.ownedTargets, [RJ.lowHalf, RJ.highHalf, RJ.v6Low, RJ.dns, RJ.socks])

        let plan = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(plan.disposition, .restore)
        XCTAssertEqual(plan.steps, [
            RestoreStep(target: RJ.socks, expectedCurrent: RJ.loopbackSOCKS, restoreTo: RJ.noSOCKS),
            RestoreStep(target: RJ.dns, expectedCurrent: RJ.topspotDNS, restoreTo: nil),
            RestoreStep(target: RJ.v6Low, expectedCurrent: RJ.utun, restoreTo: nil),
            RestoreStep(target: RJ.highHalf, expectedCurrent: RJ.utun, restoreTo: nil),
            RestoreStep(target: RJ.lowHalf, expectedCurrent: RJ.utun, restoreTo: nil),
        ])
        XCTAssertTrue(plan.preserved.isEmpty)
        XCTAssertTrue(plan.held.isEmpty)
        XCTAssertTrue(plan.isSettled == false)

        XCTAssertEqual(network.execute(plan), [])
        XCTAssertEqual(network.values, [RJ.wifiDNS: RJ.routerDNS, RJ.socks: RJ.noSOCKS])
        XCTAssertTrue(journal.remaining(after: plan).isEmpty)
        journal = journal.remaining(after: plan)
        XCTAssertTrue(journal.plan(for: .intentional, observed: network.observed).isSettled)
    }

    func testEditsByTheUserOrAnotherToolArePreserved() throws {
        var (network, journal) = try connected()
        // After Topspot's changes: the user picks their own DNS for that service,
        // a VPN client takes the low half, and someone deletes the high half.
        network.values[RJ.dns] = RJ.userDNS
        let vpnRoute = JournalValue.route(JournalRoute(interface: "utun3"))
        network.values[RJ.lowHalf] = vpnRoute
        network.values[RJ.highHalf] = nil

        let plan = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(plan.steps.map(\.target), [RJ.socks, RJ.v6Low])
        XCTAssertEqual(plan.preserved, [
            PreservedChange(target: RJ.dns, topspotSet: RJ.topspotDNS, observed: RJ.userDNS),
            PreservedChange(target: RJ.lowHalf, topspotSet: RJ.utun, observed: vpnRoute),
        ])
        XCTAssertEqual(plan.alreadyRestored, [RJ.highHalf])

        // A change that lands between planning and executing is caught by compare and set.
        network.values[RJ.v6Low] = JournalValue.route(JournalRoute(interface: "utun3"))
        XCTAssertEqual(network.execute(plan), [RJ.v6Low])
        XCTAssertEqual(network.values[RJ.dns], RJ.userDNS)
        XCTAssertEqual(network.values[RJ.lowHalf], vpnRoute)
        XCTAssertEqual(network.values[RJ.socks], RJ.noSOCKS)

        // The failed step stays owned; the next plan sees the foreign value and preserves it.
        journal = journal.remaining(after: plan, failed: [RJ.v6Low])
        XCTAssertEqual(journal.ownedTargets, [RJ.v6Low])
        let next = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertTrue(next.steps.isEmpty)
        XCTAssertEqual(next.preserved.map(\.target), [RJ.v6Low])
        XCTAssertTrue(next.isSettled)
    }

    func testCrashRecoveryFromAPersistedJournal() throws {
        var (network, journal) = try connected()
        // Write-ahead: the last change was recorded and persisted, then the app
        // crashed before making it.
        try journal.record(RJ.wifiDNS, prior: RJ.routerDNS, applied: RJ.topspotDNS)
        let persisted = try journal.encode()

        let recovered = try RouteJournal.decode(persisted)
        XCTAssertEqual(recovered, journal)
        XCTAssertEqual(recovered.policy, .restoreOrdinaryNetworking)

        let plan = recovered.plan(for: .crashRecovery, observed: network.observed)
        XCTAssertEqual(plan.reason, .crashRecovery)
        XCTAssertEqual(plan.disposition, .restore)
        XCTAssertEqual(plan.alreadyRestored, [RJ.wifiDNS])
        XCTAssertEqual(plan.steps.map(\.target), [RJ.socks, RJ.dns, RJ.v6Low, RJ.highHalf, RJ.lowHalf])
        XCTAssertEqual(network.execute(plan), [])
        XCTAssertEqual(network.values, [RJ.wifiDNS: RJ.routerDNS, RJ.socks: RJ.noSOCKS])
    }

    func testRestoreIsIdempotent() throws {
        var (network, journal) = try connected()
        let first = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(network.execute(first), [])
        let after = network.values

        // A crash after restoring but before clearing the journal: planning again
        // finds everything already restored and changes nothing.
        let again = journal.plan(for: .crashRecovery, observed: network.observed)
        XCTAssertTrue(again.steps.isEmpty)
        XCTAssertTrue(again.isSettled)
        XCTAssertEqual(again.alreadyRestored, [RJ.socks, RJ.dns, RJ.v6Low, RJ.highHalf, RJ.lowHalf])
        XCTAssertEqual(network.execute(again), [])
        // Replaying the first plan is refused step by step by compare and set.
        XCTAssertEqual(network.execute(first).count, first.steps.count)
        XCTAssertEqual(network.values, after)
        journal = journal.remaining(after: again)
        XCTAssertTrue(journal.isEmpty)
    }

    func testFailClosedHoldsOnlyAfterUnexpectedEnds() throws {
        let (network, journal) = try connected(policy: .failClosed)
        for reason in [DisconnectReason.unexpectedFailure, .crashRecovery] {
            let plan = journal.plan(for: reason, observed: network.observed)
            XCTAssertEqual(plan.disposition, .holdFailClosed)
            XCTAssertTrue(plan.steps.isEmpty)
            XCTAssertEqual(plan.held, [RJ.socks, RJ.dns, RJ.v6Low, RJ.highHalf, RJ.lowHalf])
            XCTAssertFalse(plan.isSettled)
            XCTAssertEqual(journal.remaining(after: plan), journal)
        }
        // The user's intentional disconnect is the recovery path: it always restores.
        let intentional = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(intentional.disposition, .restore)
        XCTAssertEqual(intentional.steps.count, 5)
        XCTAssertTrue(intentional.held.isEmpty)

        // The policy survives a crash with the journal.
        XCTAssertEqual(try RouteJournal.decode(try journal.encode()).policy, .failClosed)

        // Without fail-closed, an unexpected failure restores ordinary networking.
        let (plainNetwork, plain) = try connected()
        let failure = plain.plan(for: .unexpectedFailure, observed: plainNetwork.observed)
        XCTAssertEqual(failure.disposition, .restore)
        XCTAssertEqual(failure.steps.count, 5)
    }

    func testIPv4AndIPv6DefaultRoutesRestoreTheirPriorGateways() throws {
        let wifiV4 = JournalValue.route(JournalRoute(gateway: "192.168.1.1", interface: "en0"))
        let wifiV6 = JournalValue.route(JournalRoute(gateway: "fe80::1%en0", interface: "en0"))
        var network = FakeNetwork(values: [RJ.v4Default: wifiV4, RJ.v6Default: wifiV6])
        var journal = RouteJournal()
        try network.change(RJ.v4Default, to: RJ.utun, in: &journal)
        try network.change(RJ.v6Default, to: RJ.utun, in: &journal)
        // The phone's network loses IPv6: the tunnel's IPv6 half becomes a reject route.
        try network.change(RJ.v6Low, to: RJ.utun, in: &journal)
        try network.change(RJ.v6Low, to: RJ.v6Reject, in: &journal)

        let plan = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(plan.steps, [
            // Two changes to one target restore in one step, to what Topspot first found.
            RestoreStep(target: RJ.v6Low, expectedCurrent: RJ.v6Reject, restoreTo: nil),
            RestoreStep(target: RJ.v6Default, expectedCurrent: RJ.utun, restoreTo: wifiV6),
            RestoreStep(target: RJ.v4Default, expectedCurrent: RJ.utun, restoreTo: wifiV4),
        ])
        XCTAssertEqual(network.execute(plan), [])
        XCTAssertEqual(network.values, [RJ.v4Default: wifiV4, RJ.v6Default: wifiV6])
    }

    func testDNSChangedAgainAfterAUserEditRestoresTheUsersValue() throws {
        var network = FakeNetwork(values: [RJ.wifiDNS: RJ.routerDNS])
        var journal = RouteJournal()
        try network.change(RJ.wifiDNS, to: RJ.topspotDNS, in: &journal)
        network.values[RJ.wifiDNS] = RJ.userDNS               // the user's edit
        let vpnDNS = JournalValue.resolvers(["10.8.0.1", "fd00:8::1"])
        try network.change(RJ.wifiDNS, to: vpnDNS, in: &journal)

        let plan = journal.plan(for: .intentional, observed: network.observed)
        XCTAssertEqual(plan.steps, [RestoreStep(target: RJ.wifiDNS, expectedCurrent: vpnDNS, restoreTo: RJ.userDNS)])
        XCTAssertEqual(network.execute(plan), [])
        XCTAssertEqual(network.values[RJ.wifiDNS], RJ.userDNS)
    }

    func testUnreadableTargetsStayUnresolvedAndOwned() throws {
        let (network, journal) = try connected()
        var observed = network.observed
        observed.unreadable = [RJ.dns]
        let plan = journal.plan(for: .intentional, observed: observed)
        XCTAssertEqual(plan.unresolved, [RJ.dns])
        XCTAssertFalse(plan.steps.contains { $0.target == RJ.dns })
        XCTAssertFalse(plan.isSettled)
        XCTAssertEqual(journal.remaining(after: plan).ownedTargets, [RJ.dns])
    }

    func testMalformedJournalsAreRejected() throws {
        func rejects(_ json: String, _ expected: RouteJournalError, line: UInt = #line) {
            XCTAssertThrowsError(try RouteJournal.decode(Data(json.utf8)), line: line) {
                XCTAssertEqual($0 as? RouteJournalError, expected, line: line)
            }
        }
        let head = #"{"format":"topspot.route-journal","version":1,"policy":"restoreOrdinaryNetworking","entries":"#
        let utun = #"{"route":{"_0":{"interface":"utun7","reject":false}}}"#

        rejects("not json", .malformed)
        rejects(#"{"format":"something-else","version":1,"policy":"failClosed","entries":[]}"#, .malformed)
        rejects(#"{"format":"topspot.route-journal","version":2,"future":true}"#, .unsupportedVersion(2))
        rejects(#"{"format":"topspot.route-journal","version":1,"policy":"failOpen","entries":[]}"#, .malformed)
        rejects(head + #"[{"sequence":1,"target":{"teleport":{}}}]}"#, .malformed)
        rejects(head + #"[{"sequence":2,"target":{"route":{"family":"ipv4","destination":"0.0.0.0/1"}},"applied":"#
                + utun + #"},{"sequence":2,"target":{"route":{"family":"ipv4","destination":"128.0.0.0/1"}},"applied":"#
                + utun + "}]}", .sequenceNotIncreasing(2))
        rejects(head + #"[{"sequence":1,"target":{"route":{"family":"ipv4","destination":"0.0.0.0/1; rm -rf /"}},"applied":"#
                + utun + "}]}", .invalidTarget(1))
        rejects(head + #"[{"sequence":1,"target":{"route":{"family":"ipv6","destination":"0.0.0.0/1"}}}]}"#, .invalidTarget(1))
        rejects(head + #"[{"sequence":1,"target":{"dnsResolvers":{"service":"com.example.tunnel"}},"applied":"#
                + utun + "}]}", .valueMismatch(1))
        rejects(head + #"[{"sequence":1,"target":{"dnsResolvers":{"service":"com.example.tunnel"}},"applied":{"resolvers":{"_0":["1.1.1.1 -x"]}}}]}"#,
                .invalidValue(1))

        // The same checks guard recording.
        var journal = RouteJournal()
        XCTAssertThrowsError(try journal.record(.route(family: .ipv4, destination: "10.0.0.0/33"), prior: nil, applied: RJ.utun)) {
            XCTAssertEqual($0 as? RouteJournalError, .invalidTarget(1))
        }
        XCTAssertThrowsError(try journal.record(RJ.lowHalf, prior: nil, applied: .route(JournalRoute(interface: "utun7 up")))) {
            XCTAssertEqual($0 as? RouteJournalError, .invalidValue(1))
        }
        XCTAssertThrowsError(try journal.record(RJ.lowHalf, prior: nil, applied: .route(JournalRoute(gateway: "fe80::1", interface: "en0")))) {
            XCTAssertEqual($0 as? RouteJournalError, .invalidValue(1))
        }
        XCTAssertThrowsError(try journal.record(RJ.socks, prior: nil, applied: .proxy(JournalProxy(enabled: true, host: "", port: 1080)))) {
            XCTAssertEqual($0 as? RouteJournalError, .invalidValue(1))
        }
        XCTAssertThrowsError(try journal.record(.dnsResolvers(service: "a/b"), prior: nil, applied: RJ.topspotDNS)) {
            XCTAssertEqual($0 as? RouteJournalError, .invalidTarget(1))
        }
        XCTAssertTrue(journal.isEmpty)

        // Valid forms the adapter will produce are accepted.
        try journal.record(.route(family: .ipv6, destination: "8000::/1"), prior: nil, applied: RJ.v6Reject)
        try journal.record(.route(family: .ipv4, destination: "203.0.113.7/32"), prior: nil,
                           applied: .route(JournalRoute(gateway: "192.0.2.1", interface: "en0")))
        try journal.record(.route(family: .ipv6, destination: "default"), prior: nil,
                           applied: .route(JournalRoute(gateway: "fe80::1%en0")))
        try journal.record(RJ.wifiDNS, prior: nil, applied: .resolvers(["::ffff:192.0.2.1", "2001:db8::53"]))
        try journal.record(RJ.socks, prior: nil, applied: .proxy(JournalProxy(enabled: true, host: "localhost", port: 17890)))
        XCTAssertEqual(journal.entries.map(\.sequence), [1, 2, 3, 4, 5])
    }

    func testJournalSizeIsBounded() throws {
        var journal = RouteJournal()
        for _ in 0..<RouteJournal.maximumEntries {
            try journal.record(RJ.dns, prior: nil, applied: RJ.topspotDNS)
        }
        XCTAssertThrowsError(try journal.record(RJ.dns, prior: nil, applied: RJ.topspotDNS)) {
            XCTAssertEqual($0 as? RouteJournalError, .tooManyEntries(RouteJournal.maximumEntries + 1))
        }
    }
}
