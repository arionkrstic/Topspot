// Historical hardware-free tests for the retired in-process engine only.
// Not compiled into the restored Passthrough helper.
import Foundation

enum TunnelActivation {
    static func start<R>(acquire: () throws -> R, configure: (R) throws -> Void,
                         publish: (R) throws -> Void, verify: (R) throws -> Void,
                         dropPrivileges: () throws -> Void, launch: (R) throws -> Void,
                         verifyResolver: (R) throws -> Void, discard: (R) -> Void) throws -> R {
        let resources = try acquire()
        do {
            try configure(resources)
            try publish(resources)
            try verify(resources)
            try dropPrivileges()
            try launch(resources)
            try verifyResolver(resources)
            return resources
        } catch {
            discard(resources)
            throw error
        }
    }
}

/// Closing the tunnel fd on one thread while HEV may use it on another risks
/// the fd number being reused. Before handoff we close it ourselves; after
/// handoff only ending the one-shot helper process owns that teardown.
struct TunnelDescriptorOwnership {
    enum Disposition: Equatable { case closeNow, closeOnProcessExit, alreadyDiscarded }
    private var handedOff = false, discarded = false
    mutating func handOff() { precondition(!handedOff && !discarded); handedOff = true }
    mutating func discard() -> Disposition {
        if discarded { return .alreadyDiscarded }
        discarded = true
        return handedOff ? .closeOnProcessExit : .closeNow
    }
}

/// HEV has no readiness callback. Catch an immediately failing engine rather than
/// answering begin() just because Thread.start() returned. Actual forwarding is
/// separately verified by the client; a quiet thread is not evidence of Internet.
final class TunnelWorkerGate: @unchecked Sendable {
    enum Failure: LocalizedError {
        case notScheduled, exited
        var errorDescription: String? {
            switch self {
            case .notScheduled: return "The forwarding engine did not start in time."
            case .exited: return "The forwarding engine exited during startup."
            }
        }
    }
    private let entered = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var didExit = false, accepted = false
    func didEnter() { entered.signal() }

    /// Once accepted, any return from the long-running vendor call is terminal.
    func engineReturned(onActiveExit: () -> Void) {
        lock.lock(); didExit = true; let wasActive = accepted; lock.unlock()
        finished.signal()
        if wasActive { onActiveExit() }
    }

    func awaitStartup(scheduleBudget: DispatchTimeInterval = .seconds(2),
                      earlyExitGrace: DispatchTimeInterval = .milliseconds(600)) throws {
        guard entered.wait(timeout: .now() + scheduleBudget) == .success else { throw Failure.notScheduled }
        guard finished.wait(timeout: .now() + earlyExitGrace) == .timedOut else { throw Failure.exited }
        lock.lock(); defer { lock.unlock() }
        guard !didExit else { throw Failure.exited }
        accepted = true
    }
}
