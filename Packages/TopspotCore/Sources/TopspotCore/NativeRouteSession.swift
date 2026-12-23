import Foundation

/// Link readiness, an active virtual interface and independently verified Internet are
/// separate states. A helper's successful begin reply is never a connectivity result.
public enum NativeRoutePhase: String, Sendable {
    case disconnected, authenticating, establishingData, preparingRelay, preparingSystemNetworking
    case awaitingAuthorization, activatingInterface, verifyingRoute, connected, recovering, failed
}

public enum NativeRelayState: Equatable, Sendable {
    case awaitingControl, awaitingData, preparingListener, ready, switchingPath, unavailable, listenerFailed
}

public enum NativeProbeFailure: String, Error, Sendable {
    case listener, greetingWrite, greetingReply, relayTimeout, staleRelay
    case dns, transport, tls, response, payload, attribution, routeTimeout
    public var detail: String {
        switch self {
        case .listener: return "The app-owned local listener could not accept the check."
        case .greetingWrite: return "The local SOCKS greeting could not be sent."
        case .greetingReply: return "The phone did not return the expected SOCKS method reply."
        case .relayTimeout: return "The relay did not finish its SOCKS greeting in time."
        case .staleRelay: return "The authenticated relay changed during the check."
        case .dns: return "The connectivity check could not resolve its host."
        case .transport: return "The HTTPS connection could not complete."
        case .tls: return "The HTTPS connection did not pass its trust check."
        case .response: return "The connectivity service returned an unexpected HTTP response."
        case .payload: return "The expected connectivity response did not arrive."
        case .attribution: return "The HTTPS response could not be attributed to Topspot’s interface."
        case .routeTimeout: return "The routed check did not finish in time."
        }
    }
}

/// A TLS/HTTP success or a body marker alone cannot establish route ownership.
public enum NativeCanaryEvidence {
    public static func permitsFallback(after failure: NativeProbeFailure) -> Bool {
        // An observed response that wasn't attributed to this route is a topology/
        // evidence failure, not an outage at one canary host.
        failure != .attribution
    }
    public static func failure(payload: Data, marker: String, sourceAttributed: Bool) -> NativeProbeFailure? {
        guard !marker.isEmpty, !payload.isEmpty, payload.count <= 32_768,
              String(decoding: payload, as: UTF8.self).lowercased().contains(marker) else { return .payload }
        return sourceAttributed ? nil : .attribution
    }
}

public enum NativePreparation { case installed, approval, unavailable }
/// Reversible, ordered effects. All callbacks are delivered on the driver's owning
/// queue. Invalidate cancels local probes and only THIS attempt's helper/XPC.
public protocol NativeRouteEffects: AnyObject {
    func greet(_ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void)
    func prepare(_ completion: @escaping (NativePreparation) -> Void)
    func activate(_ completion: @escaping (String?) -> Void)
    func verify(interface: String, _ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void)
    /// Cancel any outstanding HTTPS work without stopping the owned interface.
    func cancelVerification()
    func maintain(interface: String, _ completion: @escaping (Bool) -> Void)
    func after(_ seconds: Double, _ body: @escaping () -> Void)
    var activationMayHaveReachedHelper: Bool { get }
    var activationFailure: String? { get }
    var failedInterface: String? { get }
    var maintenanceFailure: String? { get }
    func invalidate()
}
public extension NativeRouteEffects {
    // Effects with no outstanding network work need no cancellation.
    func cancelVerification() {}
    var failedInterface: String? { nil }
    var maintenanceFailure: String? { nil }
}

/// Used by the app and controlled fixtures. Intent lives only in memory. Every asynchronous
/// callback is bound to one generation and its own effects (including teardown). No retained
/// completion, late approval or interrupted helper can start another generation.
public final class NativeRouteSession {
    public private(set) var phase = NativeRoutePhase.disconnected
    public private(set) var detail = ""
    public private(set) var cleanupUnverified = false
    public private(set) var cleanupInterface: String?
    public private(set) var wantsRoute = false
    public var changed: (() -> Void)?
    private let make: () -> NativeRouteEffects
    private let enabled: Bool
    private var generation: UInt64 = 0
    private var effects: NativeRouteEffects?
    private var beginSent = false
    private var interface: String?
    private var relay: NativeRelayState = .awaitingControl
    private var proofGeneration: UInt64 = 0
    private var verifyBusy = false
    private var previouslyVerified = false
    private var handoff: UInt64 = 0
    private var holdingSwitch = false
    private var sleeping = false
    private let now: () -> TimeInterval
    public var canRecheckInternet: Bool { phase == .verifyingRoute && !verifyBusy && interface != nil }
    /// Starting another route cannot help until the relay is ready. In particular,
    /// a healthy, bounded handoff already owns a route that Retry must not retire.
    public var canRetryRoute: Bool {
        wantsRoute && !sleeping && !holdingSwitch && !cleanupUnverified && relay == .ready &&
            [.failed, .awaitingAuthorization, .recovering].contains(phase)
    }
    public init(enabled: Bool, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                makeEffects: @escaping () -> NativeRouteEffects) {
        self.enabled = enabled; self.now = now; make = makeEffects
    }
    private func publish(_ state: NativeRoutePhase, _ text: String) {
        guard phase != state || detail != text else { return }
        phase = state; detail = text; changed?()
    }
    private func retire() {
        generation &+= 1
        if beginSent && effects?.activationMayHaveReachedHelper != false {
            cleanupUnverified = true
            cleanupInterface = interface ?? effects?.failedInterface.flatMap { Self.validInterface($0) ? $0 : nil }
        }
        beginSent = false; holdingSwitch = false; handoff &+= 1; interface = nil; proofGeneration &+= 1; verifyBusy = false
        previouslyVerified = false
        let ended = effects; effects = nil; ended?.invalidate()
    }
    public func observedRestoration(of knownInterface: String) {
        guard !beginSent, cleanupUnverified, cleanupInterface == knownInterface else { return }
        cleanupInterface = nil; cleanupUnverified = false; changed?()
        if phase == .recovering { advance() }
    }
    public func connect() {
        guard !wantsRoute, !cleanupUnverified else { return }
        wantsRoute = true
        publish(.authenticating, "Waiting for the selected iPhone to authenticate.")
        advance()
    }
    public func disconnect() {
        wantsRoute = false; retire(); relay = .awaitingControl
        publish(.disconnected, cleanupUnverified ? "Restoration requested; not independently verified." : "")
    }
    public func suspend() {
        guard !sleeping else { return }; sleeping = true
        guard wantsRoute else { return }
        retire(); publish(.recovering, "Mac is sleeping. Waiting to verify a fresh connection after wake.")
    }
    public func wake() {
        guard sleeping else { return }; sleeping = false
        if phase == .recovering { advance() }
    }
    public func update(_ next: NativeRelayState) {
        guard next != relay else { return }
        let retryWasAvailable = canRetryRoute
        relay = next
        guard wantsRoute, !sleeping else { return }
        // Hold only an already-installed, owned interface through a brief handoff.
        // Even if an HTTPS check is still pending, invalidate its old path immediately.
        if next == .switchingPath, interface != nil,
           phase == .connected || phase == .verifyingRoute, let io = effects {
            holdingSwitch = true; handoff &+= 1; let candidate = handoff
            proofGeneration &+= 1; verifyBusy = false; previouslyVerified = false
            io.cancelVerification()
            publish(.recovering, "Switching the phone connection; waiting for the new path.")
            io.after(1.5) { [weak self] in
                guard let self, self.holdingSwitch, self.handoff == candidate else { return }
                self.retire(); self.publish(.recovering, "The new path was not ready in time. Restoration requested.")
            }
            return
        }
        if holdingSwitch && next == .ready {
            holdingSwitch = false; handoff &+= 1
            publish(.verifyingRoute, "The phone link changed. Checking the new path shortly.")
            scheduleVerification(after: 2)
            return
        }
        if next != .ready && effects != nil {
            retire()
            publish(.recovering, "Relay lost. The route was stopped before waiting for the phone.")
        }
        // Never automatically restart a system route after a failed check or a teardown with
        // unresolved state. The phone may reconnect independently while the user inspects it.
        if phase != .failed && phase != .awaitingAuthorization {
            advance()
        } else if retryWasAvailable != canRetryRoute {
            // Preserve the failure or approval request, but refresh its available actions.
            changed?()
        }
    }
    public func retry() {
        if wantsRoute, !sleeping, !cleanupUnverified, canRecheckInternet, let name = interface, let io = effects {
            verify(io, generation, name); return
        }
        guard canRetryRoute else { return }
        retire(); advance()
    }
    private func advance() {
        guard wantsRoute, !sleeping, !cleanupUnverified, effects == nil else { return }
        switch relay {
        case .awaitingControl: publish(.authenticating, "Waiting for the selected iPhone to authenticate.")
        case .awaitingData: publish(.establishingData, "Control is available; waiting for an authenticated data link.")
        case .unavailable: publish(.recovering, "The selected iPhone has no available data path.")
        case .switchingPath, .preparingListener: publish(.preparingRelay, "Waiting for the local relay to finish connecting to the phone.")
        case .listenerFailed: publish(.failed, NativeProbeFailure.listener.detail)
        case .ready:
            guard enabled else { return publish(.failed, "Relay only. System routing is not enabled in this build.") }
            start()
        }
    }
    private func live(_ id: UInt64) -> Bool { wantsRoute && !sleeping && (relay == .ready || holdingSwitch) && generation == id && effects != nil }
    private func fail(_ text: String) { retire(); publish(.failed, text) }
    private func start() {
        generation &+= 1; let id = generation
        let io = make(); effects = io
        publish(.preparingRelay, "Checking that the phone can answer through the local relay.")
        io.greet { [weak self] result in
            guard let self, self.live(id), self.phase == .preparingRelay, let io = self.effects else { return }
            if case .failure(let error) = result { return self.fail(error.detail) }
            let checkedAt = self.now()
            self.publish(.preparingSystemNetworking, "Checking macOS helper registration.")
            io.prepare { [weak self] state in
                guard let self, self.live(id), self.phase == .preparingSystemNetworking, let io = self.effects else { return }
                switch state {
                case .approval:
                    self.retire()
                    self.publish(.awaitingAuthorization, "Allow Topspot in Login Items, then retry.")
                case .unavailable: self.fail("macOS did not enable the signed routing helper.")
                case .installed:
                    let age = self.now() - checkedAt
                    guard age.isFinite, age >= 0, age < 10 else { return self.fail(
                        "The relay check expired while waiting for macOS. Retry to check it again.") }
                    self.beginSent = true
                    self.publish(.activatingInterface, "Requesting a virtual interface from the approved helper.")
                    io.activate { [weak self] value in
                        guard let self, self.live(id), self.phase == .activatingInterface,
                              let io = self.effects else { return }
                        guard let name = value, Self.validInterface(name) else {
                            return self.fail(io.activationFailure ?? "The routing helper did not confirm an interface.")
                        }
                        self.interface = name
                        self.publish(.verifyingRoute, "Interface active; Internet through that interface is not verified.")
                        self.schedulePulse(id: id, name: name)
                        self.verify(io, id, name)
                    }
                    io.after(36) { [weak self] in
                        guard let self, self.live(id), self.phase == .activatingInterface else { return }
                        self.fail("The routing helper did not reply in time. Cleanup requested.")
                    }
                }
            }
            io.after(12) { [weak self] in
                guard let self, self.live(id), self.phase == .preparingSystemNetworking else { return }
                self.fail("Checking macOS approval timed out. No interface was requested.")
            }
        }
        io.after(10) { [weak self] in
            guard let self, self.live(id), self.phase == .preparingRelay else { return }
            self.fail(NativeProbeFailure.relayTimeout.detail)
        }
    }

    private static func validInterface(_ name: String) -> Bool {
        let raw = Array(name.utf8), digits = raw.dropFirst(4)
        return raw.starts(with: Array("utun".utf8)) && (1...6).contains(digits.count)
            && digits.allSatisfy { (48...57).contains($0) }
    }
    private func schedulePulse(id: UInt64, name: String) {
        guard let io = effects, live(id) else { return }
        io.after(3) { [weak self] in
            guard let self, self.live(id), let io = self.effects else { return }
            // Liveness is independent of the optional public verification service.
            var replied = false
            io.maintain(interface: name) { [weak self] ok in
                guard !replied, let self, self.live(id) else { return }
                replied = true
                guard ok else {
                    if let reason = io.maintenanceFailure?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                        return self.fail(reason + " Cleanup requested.")
                    }
                    return self.fail("The helper lost the owned interface or the relay. Cleanup requested.")
                }
                self.schedulePulse(id: id, name: name)
            }
            io.after(6) { [weak self] in
                guard !replied, let self, self.live(id) else { return }
                self.fail("The routing helper heartbeat timed out. Cleanup requested.")
            }
        }
    }
    // One-shot, completion-relative timers. A manual retry, handoff or teardown
    // supersedes the timer even if the replacement uses the same interface name.
    private func scheduleVerification(after delay: TimeInterval) {
        let id = generation, proof = proofGeneration
        effects?.after(delay) { [weak self] in
            guard let self, self.live(id), self.proofGeneration == proof,
                  let io = self.effects, let name = self.interface else { return }
            self.verify(io, id, name)
        }
    }

    private func verify(_ io: NativeRouteEffects, _ id: UInt64, _ name: String) {
        guard !verifyBusy, live(id), relay == .ready else { return }
        proofGeneration &+= 1; let proof = proofGeneration
        verifyBusy = true
        publish(.verifyingRoute, "Checking whether an ordinary HTTPS request uses Topspot’s interface.")
        let started = now()
        let finish: (Result<Void, NativeProbeFailure>) -> Void = { [weak self] result in
            guard let self, self.live(id), self.proofGeneration == proof, self.verifyBusy else { return }
            self.verifyBusy = false
            switch result {
            case .success:
                // The main queue may deliver a late result before its deadline callback.
                guard (0..<20).contains(self.now() - started) else { return self.verificationFailed(.routeTimeout) }
                self.previouslyVerified = true
                self.publish(.connected, "The last HTTPS check went through Topspot’s interface.")
                self.scheduleVerification(after: 60)
            case .failure(let reason): self.verificationFailed(reason)
            }
        }
        io.verify(interface: name, finish)
        io.after(20) { [weak self] in
            guard let self, self.live(id), self.proofGeneration == proof, self.verifyBusy else { return }
            self.verifyBusy = false
            self.effects?.cancelVerification()
            self.verificationFailed(.routeTimeout)
        }
    }

    private func verificationFailed(_ reason: NativeProbeFailure) {
        // Only transient outages on a previously proven path can wait for recovery.
        // Never treat a pulse as HTTPS evidence or retry past an ownership failure.
        guard previouslyVerified, [.dns, .transport, .routeTimeout].contains(reason) else {
            return fail(reason.detail + " Cleanup requested; relay can be retried.")
        }
        publish(.verifyingRoute, reason.detail + " Retrying automatically in 30 seconds.")
        scheduleVerification(after: 30)
    }
}
