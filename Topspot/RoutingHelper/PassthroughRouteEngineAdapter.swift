// Adapter to the actual Passthrough utun/Hev child engine. The helper's serial
// owner is the only caller. No user defaults, dynamic command arguments or
// global route removal are accepted at this boundary.
#if os(macOS) && TOPSPOT_PASSTHROUGH_HELPER
import Foundation
import SystemConfiguration
import os

enum PassthroughRouteEngineAdapter {
    static let sourceMarker = "passthrough-utun-hev-child-v1"
    static let serviceID = UUID()
    private static var active: TunnelEngine?
    private(set) static var createdInterface: (String, UInt32)?
    private static var baseline: NativeRouteCoexistence?
    private static var observation: VPNPathObservation?
    #if TOPSPOT_EXPERIMENTAL_VPN_LINK
    private static var vpnLink: VPNLinkLease?
    private static var attemptedLink = false
    private static func supportVPN(_ plan: NativeRouteCoexistence, _ current: CoexistenceNetwork, own: String?) {
        guard !attemptedLink, plan.needsVPNLink(in: current, excluding: own),
              let overlay = NativeRouteCoexistence.overlayForLink(in: current, excluding: own),
              let index = current.packets[overlay.iface]?.index else { return }
        attemptedLink = true
        vpnLink = try? VPNLinkLease.start(overlay: overlay, index: index)
        let outcome = vpnLink?.alive == true ? "ready" : "unavailable"
        Logger(subsystem: "Topspot.routing", category: "coexistence").notice("overlay visibility link: \(outcome, privacy: .public)")
    }
    #endif
    // All records are temporary: releasing the owning store removes this
    // instance's keys, including after partial startup or abrupt parent exit.
    private static var store: SCDynamicStore?

    enum Failure: LocalizedError {
        case invalidIdentity, invalidState, publication
        var errorDescription: String? {
            switch self {
            case .invalidIdentity: return "The routing helper needs its approved system identity."
            case .invalidState: return "The Passthrough forwarding engine is not in the expected state."
            case .publication: return "Could not publish this session's temporary network service."
            }
        }
    }

    /// Only these fixed stage labels may leave the privileged process. Never expose
    /// an underlying command line, path, address, signature detail or NSError text.
    static func failureLabel(_ error: Error) -> String {
        if let failure = error as? NativeRouteCoexistence.ElectionFailure { return failure.reason }
        if let known = error as? CoexistenceIssue { return known.rawValue }
        if let failure = error as? Failure, let text = failure.errorDescription { return text }
        if error is BundledEngines.EngineFileError { return "The signed forwarding executable could not be staged." }
        if error is EngineChild.SpawnError { return "The forwarding child could not start." }
        if let failure = error as? TunnelEngine.EngineError {
            switch failure {
            case .utunOpen: return "The system tunnel interface could not be opened."
            case .command: return "The system tunnel interface or routes could not be configured."
            case .engineExited: return "The forwarding child was unavailable during setup."
            case .alreadyRunning: return "The forwarding engine was already running."
            }
        }
        return "The Passthrough engine could not complete this operation."
    }

    static func start(useCloudflareIPv6: Bool = false) throws -> String {
        guard getuid() == 0 && geteuid() == 0 else { throw Failure.invalidIdentity }
        guard active == nil else { throw Failure.invalidState }
        createdInterface = nil
        let snapshot = try NativeRouteCoexistence.preflight(useCloudflareIPv6: useCloudflareIPv6)
        let engine = TunnelEngine()
        var config = TunnelEngine.Config()
        config.socksPort = 17890
        config.username = ""; config.password = "" // peer authentication is owned by the relay mux.
        config.ipv6 = true
        config.mtu = 8500 // upstream SessionCoordinator @AppStorage default
        config.dns = snapshot.dnsServers // never silently choose public DNS
        config.publishOwnedService = { name, config in try publish(name: name, config: config, snapshot: snapshot) }
        active = engine
        baseline = snapshot
        do {
            try engine.start(config)
            guard let name = engine.interfaceName, engine.isRunning else { throw Failure.invalidState }
            #if TOPSPOT_EXPERIMENTAL_VPN_LINK
            supportVPN(snapshot, snapshot.baseline, own: nil)
            #endif
            try PassthroughStartupChecks.run(
                election: { try snapshot.validateInitialActivation(interface: name) },
                selectedResolver: { try snapshot.verifyResolverResponse(interface: name) })
            guard engine.isRunning, engine.interfaceName == name else { throw Failure.invalidState }
            observation = VPNPathObservation(snapshot, now: .now)
            Logger(subsystem: "Topspot.routing", category: "passthrough-engine").notice("passthrough-utun-hev-child-v1: engine alive after election and selected-resolver response")
            return name
        } catch {
            stop()
            throw error
        }
    }

    static func checkCoexistence() throws {
        guard let active, active.isRunning, let name = active.interfaceName, let baseline else { throw Failure.invalidState }
        let current = try NativeRouteInventory.read()
        try baseline.validateAfterActivation(current, interface: name)
        #if TOPSPOT_EXPERIMENTAL_VPN_LINK
        supportVPN(baseline, current, own: name)
        #endif
        // Reuse the renewal inventory. Never log raw interface names or DNS data.
        if let summary = observation?.sample(current, own: name, now: .now, primary: { ipv6 in
            guard let store = PassthroughRouteEngineAdapter.store else { return nil }
            let key = ipv6 ? "State:/Network/Global/IPv6" : "State:/Network/Global/IPv4"
            let state = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
            return state?["PrimaryInterface"] as? String
        }) {
            Logger(subsystem: "Topspot.routing", category: "coexistence").notice("\(summary, privacy: .public)")
        }
    }

    static func stop() {
        #if TOPSPOT_EXPERIMENTAL_VPN_LINK
        if vpnLink?.stop() == false {
            Logger(subsystem: "Topspot.routing", category: "coexistence").error("overlay visibility cleanup unconfirmed")
            // Keep an uncertain owner: a later stop can observe its exit; no
            // second experimental child may be started over an unknown one.
            attemptedLink = true
        } else {
            vpnLink = nil; attemptedLink = false
        }
        #endif
        store = nil
        active?.stop()
        active = nil
        baseline = nil
        observation = nil
    }

    private static func publish(name: String, config: TunnelEngine.Config, snapshot: NativeRouteCoexistence) throws {
        // Capture before teardown: failed election closes the utun before the XPC reply.
        createdInterface = (name, name.withCString { if_nametoindex($0) })
        let dns = try TunnelDNSPublication(servers: config.dns, search: snapshot.dnsSearchDomains,
                                           scoped: snapshot.supplementalDNS)
        guard let handle = SCDynamicStoreCreate(nil, "Topspot Passthrough routing" as CFString, nil, nil)
        else { throw Failure.publication }
        store = handle
        let base = "State:/Network/Service/" + serviceID.uuidString
        let rank = snapshot.primaryRank
        let supplemental = dns.supplemental.enumerated().map { (base + "-dns-\($0.offset)/DNS", $0.element) }
        var entries: [(String, [String:Any])] = [
            (base + "/IPv4", ["Addresses":[config.ipv4Address], "DestAddresses":[config.ipv4Gateway],
                             "Router":config.ipv4Gateway, "InterfaceName":name, "PrimaryRank":rank]),
            (base + "/DNS", dns.primary),
            (base, ["PrimaryRank":rank, "UserDefinedName":"Topspot"])]
        if config.ipv6 {
            entries.append((base + "/IPv6", ["Addresses":[config.ipv6Address], "PrefixLength":[128],
                "Router":config.ipv6Gateway, "InterfaceName":name, "PrimaryRank":rank]))
        }
        for (key, value) in supplemental + entries {
            guard SCDynamicStoreAddTemporaryValue(handle, key as CFString, value as CFDictionary)
            else { throw Failure.publication }
        }
    }
}

// The original sources only require these logging functions from their CLI.
// Never make destinations, file paths, user names or engine stderr public.
enum HelperLog {
    private static let logger = Logger(subsystem: "Topspot.routing", category: "passthrough-engine")
    static func info(_ value: String) { logger.notice("\(value, privacy: .private)") }
    static func warn(_ value: String) { logger.warning("\(value, privacy: .private)") }
    static func error(_ value: String) { logger.error("\(value, privacy: .private)") }
}
#endif