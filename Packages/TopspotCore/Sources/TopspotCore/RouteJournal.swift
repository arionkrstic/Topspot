import Foundation

// Pure bookkeeping for system-wide routing (R1, D05; see docs/ROUTING.md). Nothing
// here touches the system: an adapter (the privileged helper, later) observes the
// network, records each change it is about to make, and executes the plan this
// computes. The journal holds only what Topspot itself changed, with the value it
// observed just before, so a restore after an intentional disconnect or a crash
// puts back exactly that and leaves every later edit by the user or another tool alone.

/// The address family of a journaled route.
public enum JournalFamily: String, Codable, Hashable, Sendable {
    case ipv4
    case ipv6
}

/// Which proxy setting of a network service Topspot changed.
public enum JournalProxyKind: String, Codable, Hashable, Sendable {
    case socks
    case web
    case secureWeb
}

/// One piece of network state Topspot may own: what was changed, not its value.
public enum JournalTarget: Codable, Hashable, Sendable, CustomStringConvertible {
    /// The unscoped route at `destination`: "default", or a full address and
    /// prefix length ("0.0.0.0/1", "8000::/1"). Never netstat's abbreviated form.
    case route(family: JournalFamily, destination: String)
    /// The DNS resolvers published for a network service (its service ID).
    case dnsResolvers(service: String)
    /// One proxy setting of a network service (its service ID).
    case proxy(service: String, kind: JournalProxyKind)

    public var description: String {
        switch self {
        case .route(let family, let destination): return "route \(family.rawValue) \(destination)"
        case .dnsResolvers(let service): return "dns \(service)"
        case .proxy(let service, let kind): return "proxy \(kind.rawValue) \(service)"
        }
    }
}

/// A route as Topspot sets and observes it. The adapter must normalize what it
/// reads (`netstat`, routing socket) to the same form it recorded, because
/// ownership is decided by equality.
public struct JournalRoute: Codable, Hashable, Sendable {
    /// The next hop's address, nil for a route bound to `interface` alone.
    /// A link-local IPv6 gateway may carry its zone ("fe80::1%en0").
    public var gateway: String?
    public var interface: String?
    /// A reject route (to loopback), as the kill switch and hotspot guard add.
    public var reject: Bool

    public init(gateway: String? = nil, interface: String? = nil, reject: Bool = false) {
        self.gateway = gateway
        self.interface = interface
        self.reject = reject
    }
}

/// A proxy setting as Topspot sets and observes it.
public struct JournalProxy: Codable, Hashable, Sendable {
    public var enabled: Bool
    public var host: String
    public var port: Int

    public init(enabled: Bool, host: String, port: Int) {
        self.enabled = enabled
        self.host = host
        self.port = port
    }
}

/// The value of a `JournalTarget`. Its case must match the target's.
public enum JournalValue: Codable, Hashable, Sendable {
    case route(JournalRoute)
    case resolvers([String])
    case proxy(JournalProxy)
}

/// One change Topspot made. `prior` is what was observed just before the change
/// (nil: nothing there); `applied` is what Topspot set (nil: Topspot removed it).
public struct JournalEntry: Codable, Equatable, Sendable {
    public var sequence: UInt64
    public var target: JournalTarget
    public var prior: JournalValue?
    public var applied: JournalValue?

    public init(sequence: UInt64, target: JournalTarget, prior: JournalValue?, applied: JournalValue?) {
        self.sequence = sequence
        self.target = target
        self.prior = prior
        self.applied = applied
    }
}

/// What happens to owned state when the data path ends without an intentional
/// disconnect. An intentional disconnect always restores ordinary networking.
public enum FailurePolicy: String, Codable, Hashable, Sendable {
    /// Default: restore ordinary networking whenever the session ends.
    case restoreOrdinaryNetworking
    /// Opt-in: after an unexpected failure or a crash, keep Topspot's state
    /// (and any block it journaled) until the user disconnects on purpose.
    case failClosed
}

/// Why owned state is being restored.
public enum DisconnectReason: String, Codable, Hashable, Sendable {
    /// The user disconnected, quit, or turned system routing off.
    case intentional
    /// The data path or helper failed while the app was running.
    case unexpectedFailure
    /// A journal left by a run that crashed was found at the next start.
    case crashRecovery
}

/// The current value of each target, as the adapter observed it just now.
public struct ObservedNetworkState: Equatable, Sendable {
    /// Targets missing here are absent from the system.
    public var values: [JournalTarget: JournalValue]
    /// Targets the adapter could not read; they are neither restored nor dropped.
    public var unreadable: Set<JournalTarget>

    public init(values: [JournalTarget: JournalValue] = [:], unreadable: Set<JournalTarget> = []) {
        self.values = values
        self.unreadable = unreadable
    }

    public func value(for target: JournalTarget) -> JournalValue? { values[target] }
}

/// One restore action. The executor applies it only if the target still holds
/// `expectedCurrent` at that moment (compare and set), else treats it as preserved.
public struct RestoreStep: Equatable, Sendable {
    public var target: JournalTarget
    public var expectedCurrent: JournalValue?
    /// nil: remove the target (Topspot created it).
    public var restoreTo: JournalValue?

    public init(target: JournalTarget, expectedCurrent: JournalValue?, restoreTo: JournalValue?) {
        self.target = target
        self.expectedCurrent = expectedCurrent
        self.restoreTo = restoreTo
    }
}

/// A target someone else changed after Topspot did: left exactly as it is.
public struct PreservedChange: Equatable, Sendable {
    public var target: JournalTarget
    public var topspotSet: JournalValue?
    public var observed: JournalValue?

    public init(target: JournalTarget, topspotSet: JournalValue?, observed: JournalValue?) {
        self.target = target
        self.topspotSet = topspotSet
        self.observed = observed
    }
}

/// What to do with owned state. Every list is in reverse order of Topspot's changes.
public struct RestorePlan: Equatable, Sendable {
    public enum Disposition: String, Equatable, Sendable {
        /// Put back what Topspot changed.
        case restore
        /// Fail closed: keep Topspot's state until an intentional disconnect.
        case holdFailClosed
    }

    public var reason: DisconnectReason
    public var disposition: Disposition
    /// To execute in this order.
    public var steps: [RestoreStep]
    /// Changed by the user or another tool since Topspot's change.
    public var preserved: [PreservedChange]
    /// Already at the value Topspot found (restored before, or never applied).
    public var alreadyRestored: [JournalTarget]
    /// Could not be observed: cleanup unresolved, to surface to the user.
    public var unresolved: [JournalTarget]
    /// Kept in place by fail-closed.
    public var held: [JournalTarget]

    /// Nothing left to do or keep: the journal can be cleared once steps succeed.
    public var isSettled: Bool { steps.isEmpty && unresolved.isEmpty && held.isEmpty }
}

public enum RouteJournalError: Error, Equatable, Sendable {
    case malformed
    case unsupportedVersion(Int)
    case tooManyEntries(Int)
    case sequenceNotIncreasing(UInt64)
    case invalidTarget(UInt64)
    case valueMismatch(UInt64)
    case invalidValue(UInt64)
}

/// The record of network state Topspot changed. Write-ahead: the adapter records
/// a change and persists the journal before making it, so a crash between the two
/// leaves an entry whose target still holds `prior`, which restores as a no-op.
public struct RouteJournal: Equatable, Sendable {
    public static let format = "topspot.route-journal"
    public static let formatVersion = 1
    public static let maximumEntries = 1024
    static let maximumResolvers = 16

    public private(set) var policy: FailurePolicy
    public private(set) var entries: [JournalEntry]

    public init(policy: FailurePolicy = .restoreOrdinaryNetworking) {
        self.policy = policy
        self.entries = []
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// Each owned target once, in the order Topspot first changed it.
    public var ownedTargets: [JournalTarget] {
        var seen = Set<JournalTarget>()
        return entries.map(\.target).filter { seen.insert($0).inserted }
    }

    public mutating func setPolicy(_ policy: FailurePolicy) { self.policy = policy }

    /// Records a change before it is made. Rejects anything malformed rather than
    /// letting it reach a command line or a restore later.
    @discardableResult
    public mutating func record(_ target: JournalTarget, prior: JournalValue?, applied: JournalValue?) throws -> JournalEntry {
        guard entries.count < Self.maximumEntries else { throw RouteJournalError.tooManyEntries(entries.count + 1) }
        let entry = JournalEntry(sequence: (entries.last?.sequence ?? 0) + 1, target: target, prior: prior, applied: applied)
        try Self.validate(entry)
        entries.append(entry)
        return entry
    }

    // MARK: Persistence

    private struct Header: Decodable {
        var format: String
        var version: Int
    }

    private struct Wire: Codable {
        var format: String
        var version: Int
        var policy: FailurePolicy
        var entries: [JournalEntry]
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Wire(format: Self.format, version: Self.formatVersion, policy: policy, entries: entries))
    }

    /// Reads a persisted journal, checking every entry as `record` does.
    public static func decode(_ data: Data) throws -> RouteJournal {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.format == format else {
            throw RouteJournalError.malformed
        }
        guard header.version == formatVersion else { throw RouteJournalError.unsupportedVersion(header.version) }
        guard let wire = try? decoder.decode(Wire.self, from: data) else { throw RouteJournalError.malformed }
        guard wire.entries.count <= maximumEntries else { throw RouteJournalError.tooManyEntries(wire.entries.count) }
        var previous: UInt64 = 0
        for entry in wire.entries {
            guard entry.sequence > previous else { throw RouteJournalError.sequenceNotIncreasing(entry.sequence) }
            previous = entry.sequence
            try validate(entry)
        }
        var journal = RouteJournal(policy: wire.policy)
        journal.entries = wire.entries
        return journal
    }

    // MARK: Restore

    /// The net change Topspot made to one target: from the value it found at the
    /// start of its latest unbroken run of changes to the value it last set.
    private struct Ownership {
        var target: JournalTarget
        var firstSequence: UInt64
        var restoreTo: JournalValue?
        var applied: JournalValue?
    }

    /// Changes to one target are chained while each one's `prior` is what the one
    /// before set. A break means someone else changed it in between and Topspot
    /// then changed it again: the value Topspot found then is the one to put back.
    private var ownerships: [Ownership] {
        var order: [JournalTarget] = []
        var byTarget: [JournalTarget: [JournalEntry]] = [:]
        for entry in entries {
            if byTarget[entry.target] == nil { order.append(entry.target) }
            byTarget[entry.target, default: []].append(entry)
        }
        var result: [Ownership] = []
        for target in order {
            guard let list = byTarget[target], let last = list.last else { continue }
            var start = list.count - 1
            while start > 0 && list[start].prior == list[start - 1].applied { start -= 1 }
            result.append(Ownership(target: target, firstSequence: list[start].sequence,
                                    restoreTo: list[start].prior, applied: last.applied))
        }
        return result.sorted { $0.firstSequence > $1.firstSequence }
    }

    /// Decides what to restore, newest change first. An intentional disconnect
    /// always restores; fail-closed holds only after a failure or a crash.
    public func plan(for reason: DisconnectReason, observed: ObservedNetworkState) -> RestorePlan {
        var plan = RestorePlan(reason: reason, disposition: .restore, steps: [], preserved: [],
                               alreadyRestored: [], unresolved: [], held: [])
        let owned = ownerships
        if reason != .intentional && policy == .failClosed {
            plan.disposition = .holdFailClosed
            plan.held = owned.map(\.target)
            return plan
        }
        for ownership in owned {
            let target = ownership.target
            if observed.unreadable.contains(target) {
                plan.unresolved.append(target)
                continue
            }
            let current = observed.value(for: target)
            if current == ownership.restoreTo {
                plan.alreadyRestored.append(target)
            } else if current == ownership.applied {
                plan.steps.append(RestoreStep(target: target, expectedCurrent: current, restoreTo: ownership.restoreTo))
            } else {
                plan.preserved.append(PreservedChange(target: target, topspotSet: ownership.applied, observed: current))
            }
        }
        return plan
    }

    /// The journal to keep after executing `plan`: entries for targets still owned
    /// (held, unresolved, or whose step failed). Restored, already restored and
    /// preserved targets are no longer Topspot's.
    public func remaining(after plan: RestorePlan, failed: Set<JournalTarget> = []) -> RouteJournal {
        let keep = failed.union(plan.unresolved).union(plan.held)
        var journal = self
        journal.entries = entries.filter { keep.contains($0.target) }
        return journal
    }

    // MARK: Validation

    static func validate(_ entry: JournalEntry) throws {
        guard isValid(entry.target) else { throw RouteJournalError.invalidTarget(entry.sequence) }
        for value in [entry.prior, entry.applied].compactMap({ $0 }) {
            guard matches(value, entry.target) else { throw RouteJournalError.valueMismatch(entry.sequence) }
            guard isValid(value, for: entry.target) else { throw RouteJournalError.invalidValue(entry.sequence) }
        }
    }

    private static func matches(_ value: JournalValue, _ target: JournalTarget) -> Bool {
        switch (target, value) {
        case (.route, .route), (.dnsResolvers, .resolvers), (.proxy, .proxy): return true
        default: return false
        }
    }

    private static func isValid(_ target: JournalTarget) -> Bool {
        switch target {
        case .route(let family, let destination):
            return AddressSyntax.isPrefix(destination, family: family)
        case .dnsResolvers(let service), .proxy(let service, _):
            return AddressSyntax.isServiceID(service)
        }
    }

    private static func isValid(_ value: JournalValue, for target: JournalTarget) -> Bool {
        switch value {
        case .route(let route):
            guard case .route(let family, _) = target, route.gateway != nil || route.interface != nil else { return false }
            if let gateway = route.gateway, !AddressSyntax.isAddress(gateway, family: family, allowZone: true) { return false }
            if let interface = route.interface, !AddressSyntax.isInterfaceName(interface) { return false }
            return true
        case .resolvers(let servers):
            return servers.count <= maximumResolvers && servers.allSatisfy {
                AddressSyntax.isAddress($0, family: .ipv4, allowZone: false) || AddressSyntax.isAddress($0, family: .ipv6, allowZone: true)
            }
        case .proxy(let proxy):
            guard (0...65535).contains(proxy.port) else { return false }
            if !proxy.host.isEmpty && !AddressSyntax.isHost(proxy.host) { return false }
            return !proxy.enabled || (!proxy.host.isEmpty && proxy.port >= 1)
        }
    }
}

/// Textual checks for journal fields; they keep anything that is not plainly an
/// address, prefix, interface or service name out of commands built from it.
enum AddressSyntax {
    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber } && (Int(part) ?? 256) <= 255
        }
    }

    static func isIPv6(_ text: String) -> Bool {
        guard text.count <= 45, text.contains(":") else { return false }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        var groups = 0
        for (index, half) in halves.enumerated() where !half.isEmpty {
            let pieces = half.split(separator: ":", omittingEmptySubsequences: false)
            for (position, piece) in pieces.enumerated() {
                let isLast = index == halves.count - 1 && position == pieces.count - 1
                if isLast && piece.contains(".") {
                    guard isIPv4(String(piece)) else { return false }
                    groups += 2
                } else {
                    guard (1...4).contains(piece.count), piece.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
                    groups += 1
                }
            }
        }
        return halves.count == 2 ? groups <= 7 : groups == 8
    }

    static func isAddress(_ text: String, family: JournalFamily, allowZone: Bool) -> Bool {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let address = parts.first else { return false }
        if parts.count == 2 {
            guard allowZone, family == .ipv6, isInterfaceName(parts[1]) else { return false }
        }
        return family == .ipv4 ? isIPv4(address) : isIPv6(address)
    }

    /// "default", or a full address with an optional prefix length.
    static func isPrefix(_ text: String, family: JournalFamily) -> Bool {
        if text == "default" { return true }
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let address = parts.first, isAddress(address, family: family, allowZone: false) else { return false }
        guard parts.count == 2 else { return true }
        guard !parts[1].isEmpty, parts[1].count <= 3, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let length = Int(parts[1]) else { return false }
        return length <= (family == .ipv4 ? 32 : 128)
    }

    /// A BSD interface name ("en0", "utun12", "bridge100").
    static func isInterfaceName(_ text: String) -> Bool {
        guard let first = text.first, text.count <= 15, first.isASCII, first.isLetter else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// A network service ID: a UUID or a reverse-DNS name.
    static func isServiceID(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 128 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// An IP address or a DNS host name.
    static func isHost(_ text: String) -> Bool {
        if isIPv4(text) || isIPv6(text) { return true }
        guard text.count <= 253 else { return false }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}
