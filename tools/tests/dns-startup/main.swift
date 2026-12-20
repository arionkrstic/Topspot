// One invocation per fixture socket. Measure only verification, not process startup.
import Foundation

let port = UInt16(CommandLine.arguments[1])!
let expected = CommandLine.arguments[2] == "yes"
let start = ContinuousClock.now
let deadline = start.advanced(by: .milliseconds(1500))
let result = NativeDNSVerification.verify(server: "127.0.0.1", port: port, deadline: deadline)
let end = ContinuousClock.now
print("verify=\(result) elapsed=\(start.duration(to: end))")
// Allow poll rounding and scheduling jitter, but not a fresh budget per retry.
guard end <= deadline.advanced(by: .milliseconds(200)), result == expected else { exit(1) }
