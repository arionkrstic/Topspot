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
                let p = NativeMenuPresentation(profile: .legacyHelperComparison, phase: phase, session: session, proxyReady: listener,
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

// The ordinary host never takes credit for another service, even if its status
// observer is replayed with a comparison build’s stale .connected notification.
var isolated = 0
for phase in phases {
    for phone in sessions {
        for ready in [false, true] {
            for pending in [false, true] {
                let view = NativeMenuPresentation(profile: .relayOnly, phase: phase, session: phone,
                                                  proxyReady: ready, cleanupUnverified: pending, awaitingRecheck: true)
                precondition(!view.verified && view.internet == "Not verified" && !view.needsApproval && !view.mayRetry)
                precondition(view.networking == (pending ? "Restoration not confirmed" : "Not managed by Topspot"))
                precondition(view.mayStart == (phase == .disconnected && !pending))
                precondition(view.icon != proofIcon)
                if phone == .online(.peerWiFi) && !pending {
                    precondition(view.title == (ready ? "iPhone relay ready" : "Preparing the iPhone relay"))
                }
                isolated += 1
            }
        }
    }
}
var attachmentChecks = 0
let links: [TransportKind?] = [nil, .bluetooth, .peerWiFi, .usb]
for phone in sessions {
    for attached in links {
        for listening in [true, false] {
            for attachedMuxReady in [true, false] {
                let matches: Bool
                switch phone {
                case .online(let p), .controlRecovering(.some(let p), _): matches = .some(p) == attached
                default: matches = false
                }
                precondition(MacRelayEvidence.usable(session: phone, attached: attached, listenerReady: listening, muxReady: attachedMuxReady)
                             == (matches && listening && attachedMuxReady))
                attachmentChecks += 1
            }
        }
    }
}
// A Mux callback reports local stream attachment, not remote egress. An old
// completion (including same-kind replacement) must never restore readiness.
var receiptCases = 0
for firstLink in [TransportKind.bluetooth, .peerWiFi, .usb] {
    for nextLink in [TransportKind.bluetooth, .peerWiFi, .usb] {
        var owner = MacRelayAttachment()
        let original = owner.begin(firstLink)
        precondition(owner.isPending && owner.attached == nil)
        precondition(owner.confirm(original) && owner.attached == firstLink && !owner.isPending)
        let switchStarted = owner.begin(nextLink)
        precondition(!owner.confirm(original) && owner.isPending && owner.attached == nil)
        if firstLink != nextLink {
            owner.invalidate(firstLink)
            precondition(owner.expects(switchStarted))
        }
        owner.invalidate(nextLink)
        precondition(!owner.confirm(switchStarted) && !owner.isPending && owner.attached == nil)
        let replacement = owner.begin(nextLink)
        precondition(!owner.confirm(switchStarted) && owner.expects(replacement))
        precondition(owner.confirm(replacement) && owner.attached == nextLink)
        let present = NativeMenuPresentation(profile: .relayOnly, phase: .connected, session: .online(nextLink),
            proxyReady: MacRelayEvidence.usable(session: .online(nextLink), attached: owner.attached,
                                               listenerReady: true, muxReady: true), cleanupUnverified: false)
        precondition(present.relay == StatusPresentation.name(nextLink) && !present.verified)
        owner.invalidate()
        precondition(!owner.confirm(replacement) && owner.attached == nil)
        receiptCases += 1
    }
}
print("Local attachment receipt: \(receiptCases) first/next transport pairs; same-kind and stale callbacks cannot re-badge.")
precondition(MacConnectProfile.relayOnly.connectHelp.contains("doesn’t change"))
precondition(MacConnectProfile.legacyHelperComparison.connectHelp.contains("Legacy helper comparison"))
print("Relay-only: \(isolated) profile/phase combinations; \(attachmentChecks) session, listener and mux combinations. No hardware claim.")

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
// Ordinary startup may request an app relay, but not start the helper even if
// a local listener, all three underlays, and a stale approval exist elsewhere.
let ordinary = NativeRouteSession(enabled: false) { preconditionFailure("ordinary build requested a network settings owner") }
ordinary.connect()
ordinary.update(.ready); ordinary.retry()
ordinary.update(.switchingPath); ordinary.update(.ready)
ordinary.suspend(); ordinary.wake(); ordinary.retry(); ordinary.disconnect()
precondition(ordinary.phase == .disconnected && !ordinary.cleanupUnverified && !ordinary.canRecheckInternet)

var attempts = [InertIO]()
let machine = NativeRouteSession(enabled: true) {
    let stub = InertIO(); attempts.append(stub); return stub
}
var radio: SessionStatus = .connectingControl
var listener = false
func screen() -> NativeMenuPresentation {
    NativeMenuPresentation(profile: .legacyHelperComparison, phase: machine.phase, session: radio, proxyReady: listener, cleanupUnverified: machine.cleanupUnverified)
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
precondition(screen().internet == "Checking…" && !screen().verified)
second.verification?(.failure(.dns))
precondition(!screen().verified && !screen().mayStart && machine.detail.contains("resolve"))
machine.observedRestoration(of: "different"); precondition(machine.cleanupUnverified)
machine.observedRestoration(of: "utun42"); precondition(screen().mayRetry)
machine.retry()
let third = attempts[2]
third.greeting?(.success(())); third.registration?(.installed); third.interface?("utun42")
second.verification?(.success(())); precondition(!screen().verified)
third.verification?(.success(())); precondition(screen().verified && screen().relay == "peer-to-peer Wi-Fi")
let wifiVerification = third.verification
for next in [TransportKind.bluetooth, .usb] {
    listener = false; machine.update(.switchingPath)
    precondition(!screen().verified && screen().relay == nil && screen().icon != proofIcon)
    radio = .online(next)
    precondition(!screen().verified)
    listener = true; machine.update(.ready)
    precondition(screen().relay == StatusPresentation.name(next) && !screen().verified && machine.canRecheckInternet)
    machine.retry(); wifiVerification?(.success(()))
    precondition(!screen().verified)
    third.verification?(.success(()))
    precondition(screen().verified)
}
let originalVerification = third.verification
let expire = third.delays.last { $0.0 == 300 }!
expire.1()
let expired = NativeMenuPresentation(profile: .legacyHelperComparison, phase: machine.phase, session: radio, proxyReady: listener,
                                     cleanupUnverified: machine.cleanupUnverified, awaitingRecheck: true)
precondition(!expired.verified && expired.internet == "Check expired" && expired.icon == "clock")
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
