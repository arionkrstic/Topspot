// Signature lookup adapted from Passthrough macOS/Helper/main.swift, Apache-2.0.
import Foundation
import Security

// Versioned identify is intentionally incompatible with the trial and native rewrite;
// versioned start transmits only the opt-in DNS Bool so stale helpers fail closed.
@objc(TopspotRouteIPC) protocol RouteIPC {
    func identifyPassthroughSessionV1(_ reply: @escaping (Bool, String) -> Void)
    func startNativeSessionV2(_ useCloudflareIPv6: Bool, reply: @escaping (Bool, String) -> Void)
    func renewNativeSession(_ reply: @escaping (Bool, String) -> Void)
    func stopNativeSession()
}

enum RouteIdentity {
    static func requirement(for bundle: String) -> String? {
        guard let team = readOwnTeamIdentifier(), team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              bundle.range(of: "^[a-zA-Z0-9.-]+$", options: .regularExpression) != nil else { return nil }
        var text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(bundle)\""
        #if !DEBUG
        text += " and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        #endif
        return text
    }
    // An unsandboxed daemon cannot be registered by a sandboxed host.
    // Fail closed when code-signing metadata is unavailable; the build flag
    // alone is never evidence of the installed app's effective entitlements.
    static var permitsDirectRegistration: Bool {
        guard let info = ownSignatureInfo(), info[kSecCodeInfoTeamIdentifier as String] is String else { return false }
        guard let raw = info[kSecCodeInfoEntitlementsDict as String] else { return true }
        guard let values = raw as? [String: Any] else { return false }
        guard let sandbox = values["com.apple.security.app-sandbox"] else { return true }
        return (sandbox as? Bool) == false
    }
    private static func readOwnTeamIdentifier() -> String? {
        guard let team = ownSignatureInfo()?[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }
    private static func ownSignatureInfo() -> [String: Any]? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict
    }
}
