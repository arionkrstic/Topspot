// R1.1: compile on macOS with Routes.swift, NativeRouteCoexistence.swift and
// NativeRouteInventory.swift. Start before activation. No probes or helper calls.
// Exit 0: reported mismatches; 1: none observed; 2: no comparable snapshots.
#if os(macOS)
import Foundation
import Darwin

private typealias Row = CoexistenceNetwork.Route

private func category(_ row: Row) -> String {
    if row.prefix == CIDR("224.0.0.0/4") { return "multicast" }
    if row.prefix == CIDR("255.255.255.255/32") { return "limited-broadcast" }
    // A self route is a host whose numeric next hop is the host itself.
    if row.prefix.prefixLength == row.prefix.bytes.count * 8,
       CIDR.parse(row.gateway) == row.prefix.bytes { return "self" }
    return "other"
}

private struct Election {
    private var protected: Set<Row>?
    private(set) var compared = false

    mutating func observe(_ network: CoexistenceNetwork) -> [String] {
        let splits = network.routes.filter {
            !$0.scoped && NativeRouteCoexistence.halves.contains($0.prefix)
        }
        if splits.isEmpty {
            // Interface addresses may appear before the first split. A failed
            // preflight (including overlap) must not erase the last good one.
            if let plan = try? NativeRouteCoexistence(network) {
                // Mirror the protected-row check in validateAfterActivation.
                protected = Set(plan.baseline.routes.filter {
                    !$0.ephemeral && !$0.scoped && $0.prefix.prefixLength > 1 &&
                        plan.baseline.interfaces[$0.iface] == .pointToPoint
                })
            }
            return []
        }

        // Observe even a partial election: rollback may precede DNS readiness.
        let owners = Set(splits.map(\.iface))
        guard let protected, owners.count == 1, let owner = owners.first,
              network.interfaces[owner] == .pointToPoint,
              splits.contains(where: { !$0.unusable }) else { return [] }
        compared = true
        let missing = protected.subtracting(network.routes)
        guard !missing.isEmpty else { return [] }

        // Show every same-prefix candidate, not an arbitrary first match.
        let current = Dictionary(grouping: network.routes, by: \.prefix)
        var reports = Set<String>()
        for old in missing {
            let label = "class=\(category(old)) length=\(old.prefix.prefixLength)"
            guard let candidates = current[old.prefix] else {
                reports.insert("\(label) replacement=none")
                continue
            }
            for new in candidates {
                let replacement = new.iface == owner ? "split" : "other"
                reports.insert("\(label) replacement=\(replacement)" +
                    " gatewayChanged=\(old.gateway != new.gateway)" +
                    " scopeChanged=\(old.scoped != new.scoped)" +
                    " ownerChanged=\(old.iface != new.iface)")
            }
        }
        return reports.sorted()
    }
}

private func monitor() -> Int32 {
    let end = ContinuousClock.now.advanced(by: .seconds(300))
    var election = Election()
    while ContinuousClock.now < end {
        let deadline = min(end, ContinuousClock.now.advanced(by: .seconds(4)))
        if let snapshot = try? NativeRouteInventory.read(until: deadline), ContinuousClock.now < end {
            let reports = election.observe(snapshot)
            if !reports.isEmpty {
                for report in reports { print(report) }
                return 0
            }
        }
        guard ContinuousClock.now.advanced(by: .milliseconds(200)) < end else { break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    return election.compared ? 1 : 2
}

exit(monitor())
#endif
