import Foundation

/// Single use. Neither a delayed heartbeat nor a later session can revive a trial.
public struct RoutingLease: Sendable {
    /// The independent process watchdog is armed before any trial side effect.
    public static let hardLimitSeconds: UInt32 = 60
    private var started: TimeInterval?
    private var lastObservation: TimeInterval = 0
    private var ended = false
    private var last: TimeInterval = 0
    public init() {}
    public static func permits(consent: Bool, ready: Bool, healthy: Bool, conflict: Bool,
                               probeAge: Duration = .zero) -> Bool {
        // Include time spent waiting on the main queue and on ServiceManagement.
        consent && ready && healthy && !conflict && probeAge >= .zero && probeAge < .seconds(6)
    }
    public static func accepts(preflight: Bool, proxy: Bool, local: String?, remote: String?, port: Int?) -> Bool {
        if preflight { return proxy && remote == "127.0.0.1" && port == 17890 }
        return !proxy && (local == "10.7.0.2" || local == "fd00:7::2")
    }
    public mutating func begin(at now: TimeInterval) -> Bool {
        guard started == nil, now.isFinite else { return false }
        started = now; last = now; lastObservation = now; return true
    }
    public mutating func expired(at now: TimeInterval) -> Bool {
        guard let start = started, !ended else { return true }
        guard now.isFinite, now >= lastObservation,
              now - start < TimeInterval(Self.hardLimitSeconds), now - last < 12 else {
            ended = true
            return true
        }
        lastObservation = now  // a poll observes time but never renews a lease
        return false
    }
    public mutating func renew(at now: TimeInterval) -> Bool {
        guard !expired(at: now) else { return false }
        last = now; return true
    }
}

/// What this app instance knows about the trial, not a claim about the OS.
public enum RoutingTrialFootprint: Sendable {
    case untouched, beginSent, cleanupUnverified

    public var allowsNewTrial: Bool { self == .untouched }

    /// Record before sending IPC: a lost begin reply does not prove nothing happened.
    public mutating func beginMayReachHelper() -> Bool {
        guard allowsNewTrial else { return false }
        self = .beginSent
        return true
    }

    public mutating func stopRequested() {
        if self == .beginSent { self = .cleanupUnverified }
    }

    public func status(_ text: String) -> String {
        self == .cleanupUnverified ? text + " Network cleanup hasn’t been verified." : text
    }
}

/// Kernel-owned interface only. Never edit Wi-Fi, replace a default, delete another
/// route or install a reject route that could survive a process exit.
public struct TunnelPlan: Sendable {
    public let steps: [(path: String, args: [String])]
    public init?(interface name: String) {
        guard name.hasPrefix("utun"), (5...12).contains(name.utf8.count),
              name.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) }) else { return nil }
        var commands = [("/sbin/ifconfig", [name,"inet","10.7.0.2","10.7.0.1","mtu","1500","up"]),
                        ("/sbin/ifconfig", [name,"inet6","fd00:7::2","fd00:7::1","prefixlen","128"])]
        for subnet in ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"] {
            commands.append(("/sbin/route", ["-q","-n","add",subnet.contains(":") ? "-inet6" : "-inet",subnet,"-interface",name]))
        }
        steps = commands
    }
}
