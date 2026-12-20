// Exercise the same presenter, phase type, relay status and export recorder as the app.
// No OS calls, network, helper, authorization, radio, SwiftUI or device is involved.
import Foundation
import TopspotCore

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
    func greet(_ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) { greeting = completion }
    func prepare(_ completion: @escaping (NativePreparation) -> Void) { registration = completion }
    func activate(_ completion: @escaping (String?) -> Void) { activationMayHaveReachedHelper = true; interface = completion }
    func verify(interface: String, _ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        precondition(interface == "utun42"); verification = completion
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
let expire = third.delays.first { $0.0 == 300 }!
expire.1()
let expired = NativeMenuPresentation(phase: machine.phase, session: radio, proxyReady: listener,
                                     cleanupUnverified: machine.cleanupUnverified, awaitingRecheck: true)
precondition(!expired.verified && expired.internet == "Check needed" && expired.icon == "clock")
machine.retry()
originalVerification?(.success(())); precondition(!screen().verified)
third.verification?(.success(())); precondition(screen().verified)
machine.disconnect(); radio = .stopped; listener = false
precondition(!screen().verified && !screen().mayStart)
machine.observedRestoration(of: "utun42")
precondition(screen().mayStart && screen().title == "Disconnected")
for (_, stale) in third.delays { stale() }
third.verification?(.success(()))
precondition(third.ended == 1 && !screen().verified && attempts.count == 3)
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
resumed.retry()
let replacement = owner.verification
oldHTTPS?(.success(()))
precondition(resumed.phase == .verifyingRoute)
replacement?(.success(()))
precondition(resumed.phase == .connected)
resumed.update(.switchingPath); resumed.update(.ready)
precondition(resumed.canRecheckInternet && swaps.count == 1 && owner.ended == 0)
resumed.disconnect()
precondition(owner.ended == 1)
print("Resumed mux: stale HTTPS discarded, replacement needs fresh proof, route owner retained once.")
