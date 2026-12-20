import AppKit
import Foundation
import ServiceManagement
import SystemConfiguration
import SwiftUI
import TopspotCore

// A successful HTTPS response over ordinary Wi-Fi must never renew this trial.
private final class TrialMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let preflight: Bool
    private let lock = NSLock()
    private var match = false
    init(_ preflight: Bool) { self.preflight = preflight; super.init() }
    var accepted: Bool { lock.lock(); defer { lock.unlock() }; return match }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.transactionMetrics.count == 1, let m = metrics.transactionMetrics.first else { return }
        lock.lock(); defer { lock.unlock() }
        match = RoutingLease.accepts(preflight: preflight, proxy: m.isProxyConnection,
            local: m.localAddress, remote: m.remoteAddress, port: m.remotePort)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Trial is deliberately nonpersistent. A fresh confirmation is required every time.
final class RouteTrial: ObservableObject {
    @Published private(set) var message = "System routing off"
    @Published private(set) var running = false
    private var token = UUID()
    private var connection: NSXPCConnection?
    private var check: URLSessionDataTask?
    private var sleepObserver: NSObjectProtocol?
    private var ready = false
    private var service: SMAppService { SMAppService.daemon(plistName: "TopspotRouting.plist") }
    private var name: String { (Bundle.main.object(forInfoDictionaryKey: "PassthroughID") as? String ?? "") + ".routing" }

    init() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
            object: nil, queue: .main) { [weak self] _ in self?.stop() }
    }
    deinit {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        connection?.invalidate()
    }
    func update(_ available: Bool) {
        ready = available
        if !available && running { stop("Relay lost. Routing stopped.") }
    }
    private var conflict: Bool {
        guard let proxy = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return true }
        return ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            .contains { (proxy[$0] as? NSNumber)?.boolValue == true }
    }
    func stop(_ reason: String = "System routing off") {
        token = UUID(); running = false; message = reason
        check?.cancel(); check = nil
        (connection?.remoteObjectProxy as? RouteIPC)?.stop()
        connection?.invalidate(); connection = nil
    }
    #if TOPSPOT_ROUTING_TRIAL
    func remove() {
        stop()
        let daemon = service
        Task { @MainActor in
            do { try await daemon.unregister(); self.message = "Helper unregistered" }
            catch { self.message = "Check Login Items for helper status." }
        }
    }
    func start() {
        guard !running, ready, !conflict else { message = "Check relay and existing proxies first."; return }
        running = true; message = "Checking relay before routing…"
        let id = UUID(); token = id
        probe(id, preflight: true)
    }
    #endif
    private func current(_ id: UUID) -> Bool { running && id == token }
    private func probe(_ id: UUID, preflight: Bool) {
        guard current(id) else { return }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        if preflight {
            config.connectionProxyDictionary = ["SOCKSEnable":1, "SOCKSProxy":"127.0.0.1", "SOCKSPort":17890]
        } else { config.connectionProxyDictionary = [:] }
        let probeStarted = ContinuousClock.now
        let metrics = TrialMetrics(preflight)
        let session = URLSession(configuration: config, delegate: metrics, delegateQueue: nil)
        let endpoint = URL(string: "https://example.org/")!
        check = session.dataTask(with: endpoint) { [weak self] data, response, error in
            let ok = metrics.accepted && error == nil && response?.url == endpoint && (response as? HTTPURLResponse)?.statusCode == 200 &&
                data.map { String(decoding: $0, as: UTF8.self).contains("Example Domain") } == true
            DispatchQueue.main.async {
                guard let self, self.current(id) else { return }
                guard RoutingLease.permits(consent: self.running, ready: self.ready, healthy: ok, conflict: self.conflict,
                                           probeAge: probeStarted.duration(to: .now))
                else { self.stop("Health check failed. Routing stopped."); return }
                if preflight {
                    #if TOPSPOT_ROUTING_TRIAL
                    // Do not register a persistent Login Item until this session's
                    // bounded, explicit relay preflight passed. Approval may require a retry.
                    do {
                        if self.service.status == .notRegistered { try self.service.register() }
                        guard self.service.status == .enabled else {
                            self.stop("Approve Topspot in Login Items, then retry."); return
                        }
                    } catch { self.stop("Helper registration failed. No routes added."); return }
                    guard RoutingLease.permits(consent: self.current(id), ready: self.ready, healthy: ok,
                                               conflict: self.conflict, probeAge: probeStarted.duration(to: .now)) else {
                        self.stop("Relay check expired or network changed. Retry."); return
                    }
                    #else
                    return
                    #endif
                }
                self.request(id, first: preflight)
            }
        }
        check?.resume(); session.finishTasksAndInvalidate()
    }
    private func request(_ id: UUID, first: Bool) {
        let failed = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.current(id) else { return }
                self.stop("Trial ended. System routing off.")
            }
        }
        if first {
            let channel = NSXPCConnection(machServiceName: name, options: .privileged)
            guard let requirement = RouteIdentity.requirement(for: name) else { failed(); return }
            do { try channel.setCodeSigningRequirement(requirement) } catch { failed(); return }
            channel.remoteObjectInterface = NSXPCInterface(with: RouteIPC.self)
            channel.invalidationHandler = failed; channel.interruptionHandler = failed
            connection = channel; channel.resume()
            DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: failed)
        }
        guard let helper = connection?.remoteObjectProxyWithErrorHandler({ _ in failed() }) as? RouteIPC else { failed(); return }
        let ack: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.current(id) else { return }
                guard ok else { failed(); return }
                self.message = first ? "Checking temporary routes…" : "System routing trial • up to 60 seconds"
                DispatchQueue.main.asyncAfter(deadline: .now() + (first ? 1 : 3)) { [weak self] in
                    self?.probe(id, preflight: false)
                }
            }
        }
        if first { helper.begin(ack) } else { helper.pulse(ack) }
    }
}

struct RouteControls: View {
    @ObservedObject var trial: RouteTrial
    let available: Bool
    @State private var confirm = false
    var body: some View {
        VStack(alignment: .leading) {
            Text(trial.message).font(.subheadline)
            if !trial.running && available {
                Text("Only apps using SOCKS5 at 127.0.0.1:17890 use this relay. Leave Wi-Fi proxy settings off.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            #if TOPSPOT_ROUTING_TRIAL
            if trial.running { Button("Stop routing now") { trial.stop() } }
            else {
                Button("Test system routing…") { confirm = true }.disabled(!available)
                    .confirmationDialog("Register a privileged helper and temporarily route IPv4, IPv6 and DNS through your phone? This may interrupt Internet access. Checks contact example.org and use cellular data. Stop here or disconnect; automatic stop after 60 seconds.", isPresented: $confirm, titleVisibility: .visible) {
                        Button("Start 60-second trial") { trial.start() }
                        Button("Cancel", role: .cancel) {}
                    }
                Button("Unregister routing helper") { trial.remove() }
            }
            #endif
        }
    }
}
