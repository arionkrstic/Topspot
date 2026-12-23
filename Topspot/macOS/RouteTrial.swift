// File name retained for the project map. Normal Connect owns routing; no separate trial.
import AppKit
import Combine
import Darwin
import Foundation
import TopspotCore

/// The existing controller delivers every action and callback on the main queue. Preserve
/// the controller's nonisolated adapter protocols and enter MainActor synchronously only
/// for ServiceManagement/XPC operations whose API requires it.
final class RouteTrial: ObservableObject {
    static let cloudflareIPv6DNSKey = "topspot.routing.useCloudflareIPv6DNS"
    @Published private(set) var phase: NativeRoutePhase = .disconnected
    @Published private(set) var detail = ""
    @Published private(set) var cleanupUnverified = false
    @Published private(set) var removing = false
    @Published var useCloudflareIPv6DNS: Bool {
        didSet {
            guard useCloudflareIPv6DNS != oldValue else { return }
            defaults.set(useCloudflareIPv6DNS, forKey: Self.cloudflareIPv6DNSKey)
        }
    }
    private(set) var timeline = NativeRouteTimeline()
    private let defaults: UserDefaults
    private var sessionUseCloudflareIPv6 = false
    private var observers: [NSObjectProtocol] = []
    private var removal: (name: String, index: UInt32, serviceID: String)?
    private var cleanupTick = 0
    private lazy var session: NativeRouteSession = {
        #if TOPSPOT_NATIVE_ROUTING
        let enabled = true
        #else
        let enabled = false
        #endif
        let s = NativeRouteSession(enabled: enabled) { [weak self] in
            MacRouteEffects(useCloudflareIPv6: self?.sessionUseCloudflareIPv6 ?? false,
                mark: { [weak self] in self?.timeline.record($0) },
                receipt: { [weak self] in self?.removal = $0 })
        }
        s.changed = { [weak self] in self?.sync() }
        return s
    }()
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        _useCloudflareIPv6DNS = Published(initialValue: (defaults.object(forKey: Self.cloudflareIPv6DNSKey) as? Bool) == true)
        let n = NSWorkspace.shared.notificationCenter
        observers.append(n.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in self?.session.suspend()
        })
        observers.append(n.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.checkRestoration(); self?.session.wake()
        })
    }
    deinit { observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) } }

    private func sync() {
        dispatchPrecondition(condition: .onQueue(.main))
        if session.phase == .connected && phase != .connected { timeline.record(.routedProbeVerified) }
        phase = session.phase
        // A passive confirmation after Disconnect clears the outstanding warning,
        // even though the core's last phase-transition text predates that observation.
        detail = phase == .disconnected && !session.cleanupUnverified ? "" : session.detail
        if session.cleanupUnverified && !canCheckRestoration {
            detail += " Topspot has no matching ownership receipt, so it cannot confirm restoration or reconnect. Check the Mac’s network state independently."
        }
        timeline.record(phase)
        if cleanupUnverified != session.cleanupUnverified {
            cleanupUnverified = session.cleanupUnverified
            timeline.record(cleanupUnverified ? .restorationUnconfirmed : .restorationConfirmed)
            cleanupTick &+= 1
            if cleanupUnverified {
                let expected = cleanupTick
                for delay in [0.3, 1.0, 3.0, 8.0, 16.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.cleanupTick == expected else { return }
                        self.checkRestoration()
                    }
                }
            }
        }
    }
    /// Without this exact receipt even a passive OS lookup cannot prove restoration.
    var canCheckRestoration: Bool {
        guard session.cleanupUnverified, let item = removal else { return false }
        return session.cleanupInterface == item.name
    }
    var canRecheckInternet: Bool { session.canRecheckInternet }
    var canRetryRoute: Bool { !removing && session.canRetryRoute }
    func connect() {
        guard !removing else { return }
        checkRestoration()
        if !session.wantsRoute && !session.cleanupUnverified {
            sessionUseCloudflareIPv6 = useCloudflareIPv6DNS
        }
        session.connect()
    }
    func stop() {
        session.disconnect()
        sessionUseCloudflareIPv6 = false
    }
    func update(_ value: NativeRelayState) { session.update(value) }
    func retry() { guard !removing else { return }; checkRestoration(); session.retry() }
    func checkRestoration() {
        guard canCheckRestoration, let item = removal,
              NativeRouteRemoval.confirmed(interface: item.name, index: item.index, serviceID: item.serviceID) else { return }
        // observedRestoration can synchronously advance to another generation.
        removal = nil
        session.observedRestoration(of: item.name)
    }
    func openSettings() { MainActor.assumeIsolated { RoutingHelperClient.openSettings() } }
    func remove() {
        // Recheck the UI's gate when the confirmation is used, not just when opened.
        guard !removing, session.phase == .disconnected, !session.wantsRoute,
              !session.cleanupUnverified else { return }
        removing = true
        stop()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.removing = false }
            do {
                try await RoutingHelperClient().remove()
                self.detail = self.cleanupUnverified
                    ? "Helper unregistered. Its previous network state has not been verified as restored."
                    : "Helper unregistered."
            }
            catch { self.detail = "Could not unregister the helper. Check Login Items." }
        }
    }
}

private final class MacRouteEffects: NativeRouteEffects {
    typealias Receipt = (name: String, index: UInt32, serviceID: String)
    private let useCloudflareIPv6: Bool
    private let mark: (NativeRouteEvent) -> Void
    private let receipt: (Receipt) -> Void
    private var greeting: RouteGreeting?
    private var verification: RoutedHTTPS?
    private var retired = false
    private var expectedIndex: UInt32 = 0
    private let helper: RoutingHelperClient
    private static let knownMaintenanceStageLabels: Set<String> = [
        "The routing owner or its heartbeat expired.",
        "The routing heartbeat expired.",
        "The Passthrough forwarding engine is not in the expected state.",
        "Could not read the current routes or DNS configuration.",
        "Another tunnel already routes Internet traffic. Check its exit-node or full-tunnel setting.",
        "Another network already uses a Topspot tunnel address or split route.",
        "Topspot cannot preserve the route to an existing private or scoped DNS resolver.",
        "Another network's routes or split DNS changed; reconnect to re-evaluate them.",
        "Topspot's routed interface or selected DNS resolver is not active yet.",
        "The Passthrough engine could not complete this operation.",
        "System networking setup failed."
    ]
    @MainActor private static func safeMaintenanceFailure(_ error: Error) -> String? {
        guard let failure = error as? RoutingHelperClient.Failure else { return nil }
        switch failure {
        case .stage(let message):
            return knownMaintenanceStageLabels.contains(message) ? message : nil
        case .unsupported, .identity, .registration, .approval, .unreachable, .timeout, .cancelled, .busy:
            return failure.errorDescription
        }
    }
    var activationFailure: String?
    var maintenanceFailure: String?
    var failedInterface: String?
    var activationMayHaveReachedHelper: Bool {
        MainActor.assumeIsolated { helper.activationServiceID != nil }
    }
    init(useCloudflareIPv6: Bool, mark: @escaping (NativeRouteEvent) -> Void, receipt: @escaping (Receipt) -> Void) {
        self.useCloudflareIPv6 = useCloudflareIPv6
        self.mark = mark; self.receipt = receipt
        helper = MainActor.assumeIsolated { RoutingHelperClient() }
    }
    func greet(_ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        let g = RouteGreeting(); greeting = g
        g.start { [weak self] result in
            guard let self, !self.retired else { return }
            self.greeting = nil
            if case .success = result { self.mark(.proxyHandshakeVerified) }
            completion(result)
        }
    }
    func prepare(_ completion: @escaping (NativePreparation) -> Void) {
        MainActor.assumeIsolated {
            guard !retired else { return }
            do {
                if helper.registration == .notInstalled { mark(.registrationRequested) }
                switch try helper.prepare() {
                case .installed: mark(.helperAvailable); completion(.installed)
                case .awaitingApproval: mark(.approvalRequired); completion(.approval)
                default: completion(.unavailable)
                }
            } catch { completion(.unavailable) }
        }
    }
    func activate(_ completion: @escaping (String?) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, !self.retired else { return }
            do {
                let name = try await self.helper.begin(useCloudflareIPv6: self.useCloudflareIPv6)
                guard !self.retired else { return }
                if let id = self.helper.activationServiceID {
                    let index = name.withCString { if_nametoindex($0) }
                    self.expectedIndex = index
                    if index != 0 { self.receipt((name, index, id.uuidString)) }
                }
                self.mark(.helperConnected); self.mark(.interfaceCreated)
                // Begin acknowledges a helper-owned interface and routes; even publishing
                // DNS settings does not establish that an ordinary, fresh name resolved.
                self.mark(.routesInstalled)
                completion(name)
            } catch {
                guard !self.retired else { return }
                // Helper errors expose only a fixed vocabulary; never publish arbitrary NSError text.
                self.activationFailure = (error as? RoutingHelperClient.Failure)?.errorDescription
                if let id = helper.activationServiceID, let message = activationFailure {
                    let fields = message.split(separator: "|", maxSplits: 3)
                    if fields.count == 4, fields[0] == "receipt", let index = UInt32(fields[2]),
                       let r = NativeRouteRemoval.Receipt(interface: String(fields[1]), index: index, serviceID: id.uuidString) {
                        failedInterface = r.name
                        receipt((r.name, r.index, r.serviceID))
                        activationFailure = String(fields[3])
                    }
                }
                completion(nil)
            }
        }
    }
    func maintain(interface: String, _ completion: @escaping (Bool) -> Void) {
        maintenanceFailure = nil
        Task { @MainActor [weak self] in
            guard let self, !self.retired else { return }
            do { try await self.helper.pulse(); if !self.retired { completion(true) } }
            catch {
                guard !self.retired else { return }
                self.maintenanceFailure = Self.safeMaintenanceFailure(error)
                completion(false)
            }
        }
    }
    func verify(interface: String, _ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        let v = RoutedHTTPS(interface: interface, index: expectedIndex); verification = v
        v.start { [weak self, weak v] result in
            guard let self, let v, !self.retired, self.verification === v else { return }
            self.verification = nil
            completion(result)
        }
    }
    func cancelVerification() {
        verification?.cancel(); verification = nil
    }
    func after(_ seconds: Double, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard self?.retired == false else { return }; body()
        }
    }
    func invalidate() {
        retired = true; greeting?.cancel(); greeting = nil; cancelVerification()
        MainActor.assumeIsolated {
            if helper.activationServiceID != nil { mark(.restorationRequested) }
            helper.stop()
        }
    }
}
