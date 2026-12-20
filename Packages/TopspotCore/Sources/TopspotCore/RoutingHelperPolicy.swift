import Foundation

public enum RoutingHelperRegistration: Equatable, Sendable {
    case notInstalled, awaitingApproval, installed, unavailable
}

/// Register only as part of an explicit Connect. Enabled means eligible to run,
/// not running. Never unregister or reregister to make macOS grant approval.
public enum RoutingHelperPolicy {
    public enum Failure: Error { case unavailable, registration }
    public static func prepare(supported: Bool, status: () -> RoutingHelperRegistration,
                               register: () throws -> Void) throws -> RoutingHelperRegistration {
        guard supported else { throw Failure.unavailable }
        switch status() {
        case .installed: return .installed
        case .awaitingApproval: return .awaitingApproval
        case .unavailable: throw Failure.unavailable
        case .notInstalled:
            do { try register() }
            catch {
                // A concurrent registration or a system approval prompt can
                // change the status even when register() returns an error.
                switch status() {
                case .installed: return .installed
                case .awaitingApproval: return .awaitingApproval
                default: throw Failure.registration
                }
            }
            switch status() {
            case .installed: return .installed
            case .awaitingApproval: return .awaitingApproval
            default: throw Failure.registration
            }
        }
    }
}

/// A single owner; a lease on *fresh health* rather than a deadline on the
/// session itself. Use ContinuousClock (includes sleep) at both observations.
public struct RoutingOwnerLease: Sendable {
    public static let timeout: UInt32 = 15
    private enum State: Sendable { case idle, live(last: Double, observed: Double), ended }
    private var state: State = .idle
    public init() {}
    public mutating func begin(at time: Double) -> Bool {
        guard case .idle = state, time.isFinite else { return false }
        state = .live(last: time, observed: time); return true
    }
    public mutating func alive(at time: Double, renew: Bool = false) -> Bool {
        guard case let .live(last, observed) = state else { return false }
        guard time.isFinite, time >= observed, time - last < Double(Self.timeout) else {
            state = .ended; return false
        }
        state = .live(last: renew ? time : last, observed: time)
        return true
    }
    public mutating func end() { state = .ended }
}

/// Server-side half of the read-only receipt handshake. Start is single-use,
/// and terminal errors cannot be followed by a second privileged side effect.
public struct RoutingLaunchHandshake: Sendable {
    private enum Phase: Sendable { case waiting, identified, begun, ended }
    private var phase: Phase = .waiting
    public init() {}
    public mutating func identify() -> Bool {
        switch phase {
        case .waiting, .identified: phase = .identified; return true
        case .begun, .ended: return false
        }
    }
    public mutating func claimStart() -> Bool {
        guard case .identified = phase else { return false }
        phase = .begun; return true
    }
    public mutating func end() { phase = .ended }
}
