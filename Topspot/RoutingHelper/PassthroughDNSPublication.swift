// Topspot split-DNS projection shared with the Passthrough service adapter.
import Foundation

/// Search order matters for unqualified names. Keep original search suffixes on
/// the primary resolver, never create an empty catch-all supplemental rule, and
/// never alter another service's entries. The inventory owns policy/election.
struct TunnelDNSPublication {
    let primary: [String:Any]
    let supplemental: [[String:Any]]
    init(servers: [String], search: [String], scoped: [String:[String]]) throws {
        func validSuffix(_ s: String) -> Bool {
            guard !s.isEmpty, s.utf8.count <= 253 else { return false }
            let labels = s.split(separator: ".", omittingEmptySubsequences: false)
            return labels.allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) ||
                    (48...57).contains($0) || $0 == 45 || $0 == 95
                }
            }
        }
        guard !servers.isEmpty, search.count <= 64, scoped.count <= 64,
              search.allSatisfy(validSuffix), scoped.allSatisfy({ validSuffix($0.key) && !$0.value.isEmpty })
        else { throw InvalidPlan.unsupported }
        var first: [String:Any] = ["ServerAddresses": servers]
        if !search.isEmpty { first["SearchDomains"] = search }
        primary = first
        supplemental = scoped.sorted { $0.key < $1.key }.map { domain, addresses in
            ["ServerAddresses": addresses, "SupplementalMatchDomains": [domain],
             "SupplementalMatchDomainsNoSearch": 1] as [String:Any]
        }
    }
    enum InvalidPlan: LocalizedError {
        case unsupported
        var errorDescription: String? { "Could not preserve the existing DNS search domains." }
    }
}

/// Neither an elected DNS service nor a live engine proves a resolver answered.
/// A failure is propagated to the adapter's owned cleanup; do not try public fallbacks.
enum PassthroughStartupChecks {
    static func run(election: () throws -> Void, selectedResolver: () throws -> Void) throws {
        try election()
        try selectedResolver()
    }
}
