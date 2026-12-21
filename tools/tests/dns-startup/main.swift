// One invocation per fixture socket. Measure only verification, not process startup.
import Foundation

guard CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4,
      let port = UInt16(CommandLine.arguments[1]),
      CommandLine.arguments[2] == "yes" || CommandLine.arguments[2] == "no" else { exit(2) }
let expected = CommandLine.arguments[2] == "yes"
let server = CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "127.0.0.1"
guard server == "127.0.0.1" || server == "::1" else { exit(2) }
let start = ContinuousClock.now
let deadline = start.advanced(by: .milliseconds(1500))
let result = NativeDNSVerification.verify(server: server, port: port, deadline: deadline)
let end = ContinuousClock.now
print("verify=\(result) elapsed=\(start.duration(to: end))")
// Allow poll rounding and scheduling jitter, but not a fresh budget per retry.
guard end <= deadline.advanced(by: .milliseconds(200)), result == expected else { exit(1) }
