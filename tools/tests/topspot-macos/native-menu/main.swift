// Exercise the same presenter, phase type, relay status and export recorder as the app.
// No OS calls, network, helper, authorization, radio, SwiftUI or device is involved.
import Foundation
import TopspotCore

let a = PeerID("synthetic-b"), b = PeerID("synthetic-a")
precondition(PhoneLabels.names(for: [a], aliases: [:])[a] == "iPhone")
let fallback = PhoneLabels.names(for: [a,b], aliases: [:])
precondition(fallback == [a: "iPhone 2", b: "iPhone 1"])
precondition(fallback == PhoneLabels.names(for: [b,a], aliases: [a: " \n"]))
precondition(PhoneLabels.names(for: [a,b], aliases: [a: "  Work  "])[a] == "Work")
for alias in ["Work", "iPhone 1"] {
    let names = PhoneLabels.names(for: [a,b], aliases: [a: alias, b: alias])
    precondition(Set(names.values).count == 2 && !names.values.contains { $0.contains("synthetic") })
}
let collision = PhoneLabels.names(for: [a,b], aliases: [a: "iPhone 1"])
precondition(collision[b] == "iPhone 1" && collision[a] == "iPhone 1 (2)")
precondition(PhoneLabels.clean("Work\u{202E}spoof") == nil)
precondition(PhoneLabels.clean(String(repeating: "a", count: 100))?.count == 32)

let phases: [NativeRoutePhase] = [.disconnected, .authenticating, .establishingData, .preparingRelay,
    .preparingSystemNetworking, .awaitingAuthorization, .activatingInterface, .verifyingRoute,
    .connected, .recovering, .failed]
let sessions: [SessionStatus] = [.stopped, .permissionDenied, .controlConnected, .authenticating, .offline(.noCellular),
    .establishingData(.peerWiFi), .controlRecovering(dataStillFlowing: nil, attempt: 1),
    .online(.peerWiFi), .online(.bluetooth), .online(.usb), .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1)]
let proofIcon = "antenna.radiowaves.left.and.right"
var cases = 0
for phase in phases {
    for session in sessions {
        let hasData: Bool
        switch session {
        case .online, .controlRecovering(.some, _): hasData = true
        default: hasData = false
        }
        for listener in [false, true] {
            for restoring in [false, true] {
                let p = NativeMenuPresentation(phase: phase, session: session, proxyReady: listener,
                                               cleanupUnverified: restoring)
                let expected = phase == .connected && hasData && listener && !restoring
                precondition((p.internet == "Verified") == expected && p.verified == expected)
                precondition((p.networking == "Active") == expected)
                precondition((p.icon == proofIcon) == expected && (p.title == "Connected to iPhone") == expected)
                precondition((p.relay != nil) == (listener && hasData))
                precondition(p.needsApproval == (phase == .awaitingAuthorization && !restoring))
                if restoring {
                    precondition(p.title == "Check network restoration" && !p.mayStart && !p.mayRetry && !p.needsApproval)
                }
                cases += 1
            }
        }
    }
}

// Record a staged connection, with repeated notifications, failures and repairs.
// Assert machine-readable redaction by validating keys and whitelist values on *every* row.
var recorder = NativeRouteTimeline()
let empty = TraceRecorder(origin: 900)
precondition(recorder.merging(session: empty).isEmpty)
recorder.record(NativeRoutePhase.authenticating, now: 901)
recorder.record(NativeRoutePhase.authenticating, now: 902)
recorder.record(NativeRouteEvent.helperConnected, now: 903)
var side = TraceRecorder(origin: 900)
side.record(.dataLinkReady(.bluetooth), now: 902)
let mixed = TraceAnalysis.parse(jsonLines: recorder.merging(session: side))
precondition(mixed.malformedLines == 0 && mixed.outOfOrderLines == 0)
precondition(mixed.entries.map { $0.t } == [1, 2, 3])
precondition(mixed.entries.map { $0.kind } == ["macRoutePhase", "dataLinkReady", "macRouteEvent"])
var expected: [String] = []
var tick = 1000.0
for _ in 0..<6 {
    for phase in phases {
        recorder.record(phase, now: tick); tick += 1
        expected.append("macRoutePhase:" + phase.rawValue)
    }
    for event in NativeRouteEvent.allCases {
        recorder.record(event, now: tick); tick += 1
        expected.append("macRouteEvent:" + event.rawValue)
    }
}
let export = recorder.merging(session: empty)
let parsed = TraceAnalysis.parse(jsonLines: export)
precondition(parsed.malformedLines == 0 && parsed.outOfOrderLines == 0)
precondition(parsed.entries.map { $0.kind + ":" + $0.value } == Array(expected.suffix(64)))
for line in export.split(separator: "\n") {
    let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
    precondition(Set(obj.keys) == Set(["t", "kind", "value"]))
}
print("Native menu: \(cases) route, relay, listener and restoration combinations; 64-row redacted trace works in shipping analyzer. No device proof.")

// Drive the shipping orchestration and the shipping menu projection together. Only the
// IO boundaries are replaced. Retain old callbacks intentionally to exercise stale events.
final class InertIO: NativeRouteEffects {
    var greeting: ((Result<Void, NativeProbeFailure>) -> Void)?
    var registration: ((NativePreparation) -> Void)?
    var interface: ((String?) -> Void)?
    var verification: ((Result<Void, NativeProbeFailure>) -> Void)?
    var heartbeat: ((Bool) -> Void)?
    var delays: [(Double, () -> Void)] = []
    var activationMayHaveReachedHelper = false
    var activationFailure: String? { nil }
    var ended = 0
    var probes = 0
    var cancellations = 0
    func cancelVerification() { cancellations += 1 }
    func greet(_ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) { greeting = completion }
    func prepare(_ completion: @escaping (NativePreparation) -> Void) { registration = completion }
    func activate(_ completion: @escaping (String?) -> Void) { activationMayHaveReachedHelper = true; interface = completion }
    func verify(interface: String, _ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        precondition(interface == "utun42"); probes += 1; verification = completion
    }
    func maintain(interface: String, _ completion: @escaping (Bool) -> Void) {
        precondition(interface == "utun42"); heartbeat = completion
    }
    func after(_ seconds: Double, _ body: @escaping () -> Void) { delays.append((seconds, body)) }
    func invalidate() { ended += 1 }
}
var attempts = [InertIO]()
let machine = NativeRouteSession(enabled: true) {
    let stub = InertIO(); attempts.append(stub); return stub
}
var radio: SessionStatus = .connectingControl
var listener = false
func screen() -> NativeMenuPresentation {
    NativeMenuPresentation(phase: machine.phase, session: radio, proxyReady: listener, cleanupUnverified: machine.cleanupUnverified)
}
machine.connect(); precondition(!screen().verified && screen().title == "Connecting to iPhone")
machine.update(.awaitingData); radio = .controlConnected; precondition(!screen().verified)
machine.update(.preparingListener); radio = .online(.peerWiFi); precondition(!screen().verified)
machine.update(.ready); listener = true
let first = attempts[0]
first.greeting?(.success(())); first.registration?(.approval)
precondition(screen().needsApproval && screen().mayRetry && !screen().verified && first.ended == 1)
machine.retry()
let second = attempts[1]
first.registration?(.installed) // original auth reply must not reopen an old generation
precondition(first.interface == nil)
second.greeting?(.success(())); second.registration?(.installed); second.interface?("utun42")
precondition(screen().internet == "Checking…" && !screen().verified &&
             screen().networking == "Interface active; Internet not verified")
second.verification?(.failure(.dns))
precondition(!screen().verified && !screen().mayStart && machine.detail.contains("resolve"))
machine.observedRestoration(of: "different"); precondition(machine.cleanupUnverified)
machine.observedRestoration(of: "utun42"); precondition(screen().mayRetry)
machine.retry()
let third = attempts[2]
third.greeting?(.success(())); third.registration?(.installed); third.interface?("utun42")
second.verification?(.success(())); precondition(!screen().verified)
third.verification?(.success(())); precondition(screen().verified && screen().relay == "peer-to-peer Wi-Fi")
radio = .online(.bluetooth); precondition(screen().relay == "Bluetooth")
radio = .online(.usb); precondition(screen().relay == "USB")
let originalVerification = third.verification
guard let expire = third.delays.first(where: { $0.0 == 60 }) else {
    fatalError("Successful verification must schedule a recheck after 60 seconds")
}
expire.1()
precondition(third.probes == 2 && !screen().verified && !machine.canRecheckInternet,
             "One minute must start a real routed probe without opening the menu")
expire.1(); machine.retry()
precondition(third.probes == 2, "No overlapping manual or timer checks")
originalVerification?(.success(())); precondition(!screen().verified)
third.verification?(.success(())); precondition(screen().verified)
third.delays.last { $0.0 == 60 }!.1()
precondition(third.probes == 3 && !screen().verified)
let failed = third.verification
failed?(.failure(.dns)); failed?(.success(()))
precondition(machine.canRecheckInternet && !screen().verified && third.ended == 0)
let waiting = NativeMenuPresentation(phase: machine.phase, session: radio, proxyReady: listener,
    cleanupUnverified: false, awaitingRecheck: machine.canRecheckInternet)
precondition(!waiting.verified && waiting.internet == "Retry scheduled")
let retry = third.delays.last { $0.0 == 30 }!.1
retry(); retry(); precondition(third.probes == 4 && !screen().verified)
let hung = third.verification
third.delays.last { $0.0 == 20 }!.1()
hung?(.success(()))
precondition(third.cancellations == 1 && machine.canRecheckInternet && !screen().verified)
let pendingRetry = third.delays.last { $0.0 == 30 }!.1
machine.retry(); pendingRetry(); precondition(third.probes == 5)
third.verification?(.success(())); precondition(screen().verified)
for _ in 0..<4 {
    third.delays.last { $0.0 == 60 }!.1()
    third.verification?(.failure(.transport))
    precondition(!screen().verified && machine.canRecheckInternet)
    third.delays.last { $0.0 == 30 }!.1()
    third.verification?(.success(())); precondition(screen().verified)
}
third.delays.last { $0.0 == 60 }!.1()
precondition(third.probes == 14 && !screen().verified)
machine.disconnect(); radio = .stopped; listener = false
precondition(!screen().verified && !screen().mayStart)
machine.observedRestoration(of: "utun42")
precondition(screen().mayStart && screen().title == "Disconnected")
for (_, stale) in third.delays { stale() }
third.verification?(.success(()))
precondition(third.ended == 1 && !screen().verified && attempts.count == 3 && third.probes == 14)
print("Connection-to-menu rehearsal: consent, stale approval, unattributed/unfinished route, broken DNS, observed restoration, retry, verification, path display and disconnect.")

// A resumed mux can remain ready from the listener's point of view, even when the
// replacement has the same transport kind. In-flight HTTPS belongs to the old path.
var swaps = [InertIO]()
let resumed = NativeRouteSession(enabled: true) { let io=InertIO(); swaps.append(io); return io }
resumed.connect(); resumed.update(.ready)
let owner = swaps[0]
owner.greeting?(.success(())); owner.registration?(.installed); owner.interface?("utun42")
let oldHTTPS = owner.verification
resumed.update(.switchingPath); resumed.update(.ready)
precondition(swaps.count == 1 && owner.ended == 0 && resumed.canRecheckInternet,
             "A completed brief handoff during verification must not create another route or reuse old proof")
oldHTTPS?(.success(()))
precondition(resumed.phase == .verifyingRoute && resumed.canRecheckInternet)
precondition(owner.cancellations == 1)
owner.delays.last { $0.0 == 2 }!.1()
precondition(owner.probes == 2)
let replacement = owner.verification
oldHTTPS?(.success(()))
precondition(resumed.phase == .verifyingRoute)
replacement?(.success(()))
precondition(resumed.phase == .connected)
resumed.update(.switchingPath); resumed.update(.ready)
precondition(resumed.canRecheckInternet && swaps.count == 1 && owner.ended == 0)
owner.delays.last { $0.0 == 2 }!.1()
resumed.update(.unavailable); owner.verification?(.success(()))
precondition(resumed.phase == .recovering && resumed.cleanupUnverified)
resumed.disconnect()
precondition(owner.ended == 1)

var clock = 0.0
let delayed = InertIO()
let slow = NativeRouteSession(enabled: true, now: { clock }) { delayed }
slow.connect(); slow.update(.ready)
delayed.greeting?(.success(())); delayed.registration?(.installed); delayed.interface?("utun42")
delayed.verification?(.success(())); delayed.delays.first { $0.0 == 60 }!.1()
clock += 21; delayed.verification?(.success(()))
precondition(slow.phase == .verifyingRoute && slow.canRecheckInternet)
delayed.delays.last { $0.0 == 30 }!.1(); clock += 21
delayed.verification?(.failure(.attribution))
precondition(slow.phase == .failed && slow.cleanupUnverified)

for failure: NativeProbeFailure? in [nil, .attribution, .tls, .response, .payload] {
    let io = InertIO()
    let route = NativeRouteSession(enabled: true) { io }
    route.connect(); route.update(.ready)
    io.greeting?(.success(())); io.registration?(.installed); io.interface?("utun42")
    io.verification?(.success(())); io.delays.first { $0.0 == 60 }!.1()
    if let failure { io.verification?(.failure(failure)) }
    else { io.delays.first { $0.0 == 3 }!.1(); io.heartbeat?(false) }
    io.verification?(.success(())); for (_, stale) in io.delays { stale() }
    precondition(route.phase == .failed && route.cleanupUnverified && io.probes == 2 && io.ended == 1)
}
print("Automatic HTTPS refresh, timeout, retry, handoff, route loss, stale callbacks, disconnect and local labels passed.")
