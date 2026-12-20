// Offline harness; no utun(), launchd, routing, DNS, credentials or SB privileges.
import Foundation
guard getuid() != 0 && geteuid() != 0 else { exit(77) }
if CommandLine.arguments == [CommandLine.arguments[0], EngineProcess.flag] { EngineProcess.run() }
if CommandLine.arguments == [CommandLine.arguments[0], "--config-only"] {
    var c = TunnelEngine.Config()
    c.socksPort = 17890; c.ipv6 = true; c.mtu = 8500
    print(TunnelEngine.yaml(for: c), terminator: "")
    exit(0)
}
if CommandLine.arguments == [CommandLine.arguments[0], "--check-staging"] {
    // Synthetic stat values only: no privileged file creation or actual staging.
    var info = stat()
    info.st_uid = 0; info.st_mode = S_IFDIR | 0o700
    precondition(BundledEngines.privateStageMetadata(info, directory: true))
    info.st_mode = S_IFDIR | 0o750
    precondition(!BundledEngines.privateStageMetadata(info, directory: true))
    info.st_mode = S_IFLNK | 0o700
    precondition(!BundledEngines.privateStageMetadata(info, directory: true))
    info.st_mode = S_IFREG | 0o700; info.st_nlink = 1
    precondition(BundledEngines.privateStageMetadata(info, directory: false))
    info.st_nlink = 2
    precondition(!BundledEngines.privateStageMetadata(info, directory: false))
    info.st_nlink = 1; info.st_uid = 501
    precondition(!BundledEngines.privateStageMetadata(info, directory: false))
    exit(0)
}
if CommandLine.arguments == [CommandLine.arguments[0], "--check-startup"] {
    enum GateFailure: Error { case election, resolver }
    precondition(PassthroughRouteEngineAdapter.failureLabel(CoexistenceIssue.dnsResponse) == CoexistenceIssue.dnsResponse.rawValue)
    let sensitive = "sensitive input not to echo"
    let errors: [Error] = [TunnelEngine.EngineError.command(sensitive, 9), TunnelEngine.EngineError.utunOpen(sensitive),
                           BundledEngines.EngineFileError.unsigned(sensitive), NSError(domain: sensitive, code: 9)]
    for error in errors { precondition(!PassthroughRouteEngineAdapter.failureLabel(error).contains(sensitive)) }
    for failing in ["none", "election", "resolver"] {
        var phases: [String] = []
        do {
            try PassthroughStartupChecks.run(election: {
                phases.append("election")
                if failing == "election" { throw GateFailure.election }
            }, selectedResolver: {
                phases.append("resolver")
                if failing == "resolver" { throw GateFailure.resolver }
            })
            precondition(failing == "none")
        } catch GateFailure.election { precondition(failing == "election") }
          catch GateFailure.resolver { precondition(failing == "resolver") }
          catch { preconditionFailure("unexpected failure") }
        precondition(phases == (failing == "election" ? ["election"] : ["election", "resolver"]))
    }
    exit(0)
}
exit(64)
