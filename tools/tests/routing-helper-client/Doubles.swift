import Foundation
// Test substitutions in this standalone executable ONLY: no ServiceManagement, Mach service, files or sockets.
enum Bundle {
    static let main = Info()
    struct Info {
        var bundleIdentifier: String? { "org.fixture.mac" }
        func object(forInfoDictionaryKey key: String) -> Any? { key == "PassthroughID" ? "org.fixture" : nil }
    }
}
enum RouteIdentity {
    static var permitsDirectRegistration = true
    static func requirement(for bundle: String) -> String? {
        bundle == "org.fixture.routing" ? "fixture requirement, not a security boundary" : nil
    }
}
final class SMAppService {
    enum Status { case enabled, requiresApproval, notRegistered, notFound }
    static let stub = SMAppService()
    static func daemon(plistName: String) -> SMAppService { precondition(plistName == "TopspotRouting.plist"); return stub }
    static func openSystemSettingsLoginItems() {}
    var status = Status.notRegistered
    var registrations = 0, removals = 0
    func register() throws { registrations += 1; status = .requiresApproval }
    func unregister() async throws { removals += 1; status = .notRegistered }
}
protocol RouteIPC {
    func identifyPassthroughSessionV1(_ reply: @escaping (Bool,String) -> Void)
    func startNativeSessionV2(_ useCloudflareIPv6: Bool, reply: @escaping (Bool,String) -> Void)
    func renewNativeSession(_ reply: @escaping (Bool,String) -> Void)
    func stopNativeSession()
}
final class NSXPCInterface { init(with: Any.Type) {} }
final class NSXPCConnection {
    private struct StaleHelperError: Error {}
    enum Options { case privileged }
    static var latest: NSXPCConnection?
    static var starts = 0, renewals = 0
    static var lastUseCloudflareIPv6: Bool?
    static var mode = "normal"
    var remoteObjectInterface: NSXPCInterface?
    var interruptionHandler: (@Sendable () -> Void)?
    var invalidationHandler: (@Sendable () -> Void)?
    private var errorHandler: ((Error) -> Void)?
    var invalid = false, requirementApplied = false
    var saved: ((Bool,String) -> Void)?
    let id = UUID()
    init(machServiceName: String, options: Options) { precondition(machServiceName == "org.fixture.routing"); Self.latest = self }
    func setCodeSigningRequirement(_ s: String) throws { precondition(!s.isEmpty); requirementApplied = true }
    func resume() { precondition(requirementApplied && remoteObjectInterface != nil) }
    func invalidate() { guard !invalid else { return }; invalid = true; errorHandler = nil; invalidationHandler?() }
    func remoteObjectProxyWithErrorHandler(_ handler: @escaping (Error) -> Void) -> Any { errorHandler = handler; return self }
}
extension NSXPCConnection: RouteIPC {
    func identifyPassthroughSessionV1(_ reply: @escaping (Bool,String) -> Void) {
        reply(true, Self.mode == "badReceipt" ? "bad" : id.uuidString)
    }
    func startNativeSessionV2(_ useCloudflareIPv6: Bool, reply: @escaping (Bool,String) -> Void) {
        Self.starts += 1
        Self.lastUseCloudflareIPv6 = useCloudflareIPv6
        switch Self.mode {
        case "pause": saved = reply
        case "staleHelper":
            errorHandler?(StaleHelperError())
            invalidate()
        case "badInterface": reply(true,"not-owned")
        case "reject": reply(false,"Deliberate engine refusal.")
        default: reply(true,"utun17")
        }
    }
    func renewNativeSession(_ reply: @escaping (Bool,String) -> Void) {
        Self.renewals += 1; reply(true,"")
    }
    func stopNativeSession() {}
}
