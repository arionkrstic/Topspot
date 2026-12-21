// Registration and a narrow, mutually identified XPC channel to our embedded
// macOS daemon. Derived from Passthrough HelperClient (Apache-2.0); no privileged
// configuration values, shell requests, or automatic unregistration are exposed.
import Foundation
import ServiceManagement
import TopspotCore

@MainActor final class RoutingHelperClient {
    private let service = SMAppService.daemon(plistName: "TopspotRouting.plist")
    private var channel: NSXPCConnection?
    private var generation = UUID()
    // Kept across stop for read-only restoration checks. A service identifier
    // is not itself proof that the kernel removed an interface or routes.
    private(set) var activationServiceID: UUID?
    private enum Request { case identify, start(useCloudflareIPv6: Bool), renew }
    private var removing = false
    private var pending: (id: UUID, finish: (Result<String, Error>) -> Void)?
    private var serviceName: String? {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "PassthroughID") as? String,
              Bundle.main.bundleIdentifier == base + ".mac" else { return nil }
        return base + ".routing"
    }
    enum Failure: LocalizedError {
        case unsupported, identity, registration, approval, unreachable, timeout, cancelled, busy, stage(String)
        var errorDescription: String? {
            switch self {
            case .unsupported: return "This build does not include native system networking."
            case .identity: return "Use the signed direct-distribution Topspot app with its matching embedded helper. The sandboxed app cannot register it."
            case .registration: return "macOS could not register the helper. Move the signed Topspot app to Applications and check Login Items & Extensions."
            case .approval: return "Allow Topspot in System Settings → General → Login Items & Extensions."
            case .unreachable: return "The signed routing helper did not answer. Check that this copy of Topspot is in Applications and allowed in Login Items."
            case .timeout: return "The routing helper did not respond in time. The connection was closed."
            case .cancelled: return "The routing session was stopped."
            case .busy: return "Another routing operation is still in progress."
            case .stage(let message): return message
            }
        }
    }
    var registration: RoutingHelperRegistration {
        #if TOPSPOT_NATIVE_ROUTING
        switch service.status {
        case .enabled: return .installed
        case .requiresApproval: return .awaitingApproval
        case .notRegistered: return .notInstalled
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
        #else
        return .unavailable
        #endif
    }
    private func identity() throws -> (String, String) {
        guard RouteIdentity.permitsDirectRegistration, let name = serviceName, let requirement = RouteIdentity.requirement(for: name) else {
            throw Failure.identity
        }
        return (name, requirement)
    }
    func prepare() throws -> RoutingHelperRegistration {
        #if TOPSPOT_NATIVE_ROUTING
        guard !removing else { throw Failure.busy }
        _ = try identity()
        do {
            return try RoutingHelperPolicy.prepare(supported: true, status: { self.registration },
                                                   register: { try self.service.register() })
        } catch { throw Failure.registration }
        #else
        throw Failure.unsupported
        #endif
    }
    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    func begin(useCloudflareIPv6: Bool = false) async throws -> String {
        guard !removing, channel == nil else { throw Failure.busy }
        activationServiceID = nil
        guard registration == .installed else {
            if registration == .awaitingApproval { throw Failure.approval }
            throw Failure.registration
        }
        let (name, requirement) = try identity()
        let c = NSXPCConnection(machServiceName: name, options: .privileged)
        try c.setCodeSigningRequirement(requirement)
        c.remoteObjectInterface = NSXPCInterface(with: RouteIPC.self)
        let gen = UUID()
        let lost: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.lost(gen) }
        }
        c.interruptionHandler = lost
        c.invalidationHandler = lost
        generation = gen
        channel = c
        c.resume()
        let token = try await call(gen, timeout: 5, request: .identify)
        guard generation == gen else { throw Failure.cancelled }
        guard let serviceID = UUID(uuidString: token) else { stop(); throw Failure.unreachable }
        activationServiceID = serviceID  // set before sending any request that can install routes
        let nameOfInterface = try await call(gen, timeout: 28, request: .start(useCloudflareIPv6: useCloudflareIPv6))
        guard generation == gen else { throw Failure.cancelled }
        // Do not report active on an empty / malformed reply, e.g. a stale binary.
        let bytes = Array(nameOfInterface.utf8)
        guard (5...12).contains(bytes.count), nameOfInterface.hasPrefix("utun"),
              bytes.dropFirst(4).allSatisfy({ (48...57).contains($0) }) else {
            stop(); throw Failure.unreachable
        }
        return nameOfInterface
    }
    func pulse() async throws {
        let gen = generation
        _ = try await call(gen, timeout: 5, request: .renew)
        guard generation == gen else { throw Failure.cancelled }
    }
    private func call(_ gen: UUID, timeout: TimeInterval, request: Request) async throws -> String {
        guard generation == gen, let c = channel else { throw Failure.unreachable }
        guard pending == nil else { throw Failure.busy }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            self.pending = (id, { continuation.resume(with: $0) })
            // Every completion verifies its exact operation and session. A late
            // reply, timeout or invalidation cannot terminate a reconnect.
            let finish: @Sendable (Result<String, Failure>) -> Void = { [weak self] result in
                Task { @MainActor in self?.finish(gen, id, result) }
            }
            guard let p = c.remoteObjectProxyWithErrorHandler({ _ in finish(.failure(.unreachable)) }) as? RouteIPC
            else { finish(.failure(.unreachable)); return }
            let reply: (Bool, String) -> Void = { ok, detail in
                if ok { finish(.success(detail)) }
                else { finish(.failure(.stage(detail.isEmpty ? "System networking setup failed." : String(detail.prefix(160))))) }
            }
            switch request {
            case .identify: p.identifyPassthroughSessionV1(reply)
            case .start(let useCloudflareIPv6): p.startNativeSessionV2(useCloudflareIPv6, reply: reply)
            case .renew: p.renewNativeSession(reply)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(.failure(.timeout)) }
        }
    }
    private func finish(_ gen: UUID, _ id: UUID, _ result: Result<String, Failure>) {
        guard generation == gen, let p = pending, p.id == id else { return }
        pending = nil
        if case .failure = result { stop() }
        p.finish(result.mapError { $0 as Error })
    }
    private func lost(_ gen: UUID) {
        guard generation == gen else { return }
        if let p = pending { finish(gen, p.id, .failure(.unreachable)) } else { stop() }
    }
    func stop() {
        generation = UUID()
        let p = pending; pending = nil
        let old = channel; channel = nil
        // Peer invalidation is authoritative even when stop loses a race with
        // XPC delivery. This is a teardown request, not an OS restoration proof.
        if let old {
            (old.remoteObjectProxyWithErrorHandler { _ in } as? RouteIPC)?.stopNativeSession()
            old.invalidate()
        }
        p?.finish(.failure(Failure.cancelled))
    }
    func remove() async throws {
        #if TOPSPOT_NATIVE_ROUTING
        _ = try identity()
        guard !removing else { throw Failure.busy }
        removing = true; defer { removing = false }
        stop()
        if service.status == .notRegistered { return }
        try await service.unregister()
        guard service.status == .notRegistered || service.status == .notFound else {
            throw Failure.stage("macOS has not confirmed helper removal. Check Login Items & Extensions.")
        }
        #else
        throw Failure.unsupported
        #endif
    }
    deinit { channel?.invalidate() }
}
