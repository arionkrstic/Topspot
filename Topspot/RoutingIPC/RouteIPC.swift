// Signature lookup adapted from Passthrough macOS/Helper/main.swift, Apache-2.0.
import Foundation
import Security

// New selectors are intentionally incompatible with the old 60-second trial:
// an old launchd registration cannot acknowledge a production connection.
@objc(TopspotRouteIPC) protocol RouteIPC {
    func identifyNativeSession(_ reply: @escaping (Bool, String) -> Void)
    func startNativeSession(_ reply: @escaping (Bool, String) -> Void)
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
    private static func readOwnTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }
}
