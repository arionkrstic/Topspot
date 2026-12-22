import Foundation

/// No sockets, system helpers, shell, URLSession or Apple APIs. Exercise the exact
/// coordinator invoked by ClientController; the only doubles are its effects.
final class Effects: NativeRouteEffects {
    var greeted: ((Result<Void, NativeProbeFailure>) -> Void)?
    var prepared: ((NativePreparation) -> Void)?
    var activated: ((String?) -> Void)?
    var verified: ((Result<Void, NativeProbeFailure>) -> Void)?
    var maintained: ((Bool) -> Void)?
    var timers: [(Double, () -> Void)] = []
    var calls: [String] = []
    var activationMayHaveReachedHelper = true
    var activationFailure: String?
    var maintenanceFailure: String?
    var failedInterface: String?
    func greet(_ f: @escaping (Result<Void, NativeProbeFailure>) -> Void) { calls.append("greet"); greeted=f }
    func prepare(_ f: @escaping (NativePreparation) -> Void) { calls.append("prepare"); prepared=f }
    func activate(_ f: @escaping (String?) -> Void) { calls.append("begin"); activated=f }
    func verify(interface: String, _ f: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        calls.append("verify:"+interface); verified=f
    }
    func maintain(interface: String, _ f: @escaping (Bool) -> Void) { calls.append("pulse"); maintained=f }
    func after(_ seconds: Double, _ f: @escaping () -> Void) { timers.append((seconds,f)) }
    func invalidate() { calls.append("stop") }
    func fire(_ seconds: Double) {
        guard let index=timers.firstIndex(where:{$0.0==seconds}) else { fatalError("missing timer") }
        timers.remove(at:index).1()
    }
}
var count=0
func check(_ condition: @autoclosure ()->Bool, _ message:String) {
    precondition(condition(),message); count += 1
}
func make(_ e:Effects, enabled:Bool = true)->NativeRouteSession {
    let s=NativeRouteSession(enabled: enabled){e}; s.update(.ready)
    check(e.calls.isEmpty, "readiness is not permission"); s.connect(); return s
}
func begin(_ s:NativeRouteSession, _ e:Effects) {
    e.greeted?(.success(())); e.prepared?(.installed); e.activated?("utun17")
}
do {
    let e=Effects(),s=make(e); e.greeted?(.success(())); e.prepared?(.installed)
    e.failedInterface="utun17"; e.activationFailure="split DNS changed"; e.activated?(nil)
    check(s.phase == .failed && s.cleanupUnverified && !e.calls.contains("verify:utun17"),"failed activation must not verify as active")
    s.observedRestoration(of:"utun18"); check(s.cleanupUnverified,"other interface cannot clear failed start")
    s.observedRestoration(of:"utun17"); check(!s.cleanupUnverified,"failed start lost its interface receipt")
}
do {
    let e=Effects(), s=make(e); begin(s,e)
    check(e.calls==["greet","prepare","begin","verify:utun17"], "explicit consent and prerequisites in order")
    check(s.phase == .verifyingRoute, "begin isn’t internet")
    e.verified?(.success(()))
    check(s.phase == .connected, "independent attributed proof")
    for _ in 0..<24 { e.fire(3); e.maintained?(true) }
    check(s.phase == .connected && e.calls.filter{$0=="begin"}.count==1, "long session; no hard cutoff or second route")
    s.update(.ready); check(e.calls.filter{$0=="begin"}.count==1, "same relay leaves route alone")
    s.disconnect(); check(e.calls.last=="stop" && s.cleanupUnverified && !s.wantsRoute,"ordered release")
    s.connect(); check(!s.wantsRoute,"unverified restoration blocks reapply")
    s.observedRestoration(of:"utun42"); check(s.cleanupUnverified,"wrong receipt cannot clear")
    s.observedRestoration(of:"utun17"); check(!s.cleanupUnverified,"matching receipt clears")
}
do {
    let e=Effects(), s=make(e); e.greeted?(.failure(.greetingReply))
    check(s.phase == .failed && !e.calls.contains("prepare") && !s.cleanupUnverified,"failed relay does not register")
    s.retry(); e.greeted?(.success(())); e.prepared?(.approval)
    check(s.phase == .awaitingAuthorization && !e.calls.contains("begin"),"pending approval never activates")
    s.retry(); check(e.calls.last=="greet","approval retry starts with new proof")
}
do {
    let e=Effects(),s=make(e); e.greeted?(.success(()));e.prepared?(.installed);let old=e.activated
    s.disconnect();old?("utun3");check(!e.calls.contains("verify:utun3") && s.cleanupUnverified,"stale begin reply after stop")
}
do {
    let e=Effects(),s=make(e); begin(s,e); e.fire(3); e.maintained?(true)
    check(s.phase == .verifyingRoute,"ownership heartbeat independent of public site")
    e.verified?(.failure(.attribution));check(s.phase == .failed && e.calls.last=="stop","unattributed HTTPS cannot claim Internet")
}
do {
    let e=Effects(),s=make(e); begin(s,e);e.verified?(.success(()));e.fire(3);e.fire(6);e.maintained?(true)
    check(s.phase == .failed && e.calls.last=="stop","late ack cannot revive missed heartbeat")
}
do {
    let e=Effects(),s=make(e); begin(s,e); e.verified?(.success(()))
    let reason="Another network's routes or split DNS changed; reconnect to re-evaluate them."
    e.fire(3); let pulse=e.maintained; e.maintenanceFailure=reason; pulse?(false)
    check(s.phase == .failed && s.detail.contains(reason) && s.cleanupUnverified && s.cleanupInterface=="utun17" && e.calls.filter{$0=="stop"}.count==1,"negative heartbeat retains safe reason with cleanup and single stop")
    pulse?(true); e.fire(6)
    check(s.phase == .failed && s.detail.contains(reason) && e.calls.filter{$0=="stop"}.count==1,"late heartbeat reply or timeout cannot overwrite failure or stop twice")
}
do {
    let e=Effects(),s=make(e); begin(s,e); e.verified?(.success(()))
    e.fire(3); e.maintained?(false)
    check(s.phase == .failed && s.detail=="The helper lost the owned interface or the relay. Cleanup requested." && s.cleanupUnverified && s.cleanupInterface=="utun17" && e.calls.filter{$0=="stop"}.count==1,"nil maintenanceFailure keeps fallback message with cleanup and single stop")
}
do {
    let first=Effects(),second=Effects(); var created=0
    let s=NativeRouteSession(enabled:true){ created += 1; return created==1 ? first : second }
    s.update(.ready); s.connect(); begin(s,first); first.verified?(.success(()))
    first.fire(3); let stale=first.maintained
    first.maintenanceFailure="Another network's routes or split DNS changed; reconnect to re-evaluate them."
    s.disconnect(); let stoppedDetail=s.detail; stale?(false)
    check(s.phase == .disconnected && s.detail==stoppedDetail && s.cleanupUnverified && first.calls.filter{$0=="stop"}.count==1,"stale negative heartbeat after disconnect is ignored")
    s.observedRestoration(of:"utun17"); s.update(.ready); s.connect(); begin(s,second); second.verified?(.success(()))
    stale?(false)
    check(s.phase == .connected && !s.cleanupUnverified && second.calls.filter{$0=="stop"}.isEmpty && first.calls.filter{$0=="stop"}.count==1,"stale negative heartbeat cannot fail a newer session")
}
do {
    let e=Effects(),s=make(e); e.fire(10); e.greeted?(.success(()));check(s.phase == .failed && !e.calls.contains("prepare"),"late greeting rejected")
}
do {
    let e=Effects(),s=make(e);begin(s,e);let pending=e.verified
    s.update(.unavailable);pending?(.success(()));check(s.phase == .recovering && s.cleanupUnverified,"link loss tears down before stale HTTP result")
}
do {
    let e=Effects(),s=make(e);e.greeted?(.success(()));e.prepared?(.installed);e.fire(36)
    check(s.cleanupUnverified && s.cleanupInterface==nil && s.phase == .failed,"lost begin reply not proof of no state")
}
do {
    let e=Effects(),s=make(e,enabled:false);check(e.calls.isEmpty && s.phase == .failed,"relay-only target cannot register")
}
do {
    let e=Effects(),s=make(e);e.greeted?(.success(()));e.fire(12);e.prepared?(.installed)
    check(s.phase == .failed && !e.calls.contains("begin"),"lost prepare cannot advance")
}
do {
    let e=Effects(),s=make(e);begin(s,e);e.verified?(.success(()));e.fire(60)
    check(s.phase == .verifyingRoute && !e.calls.contains("stop"),"checking again without renewing stale proof")
    check(e.calls.filter{$0=="verify:utun17"}.count == 2,"scheduled refresh sends a second check")
    e.verified?(.failure(.transport))
    s.retry();e.verified?(.success(()));check(s.phase == .connected && e.calls.filter{$0=="begin"}.count==1,"user rechecks without route churn")
}
do {
    let e=Effects(),s=make(e);e.greeted?(.success(()));e.prepared?(.installed)
    e.activationMayHaveReachedHelper=false;e.activated?(nil)
    check(!s.cleanupUnverified,"failed identity handshake before mutating IPC did not leave artifacts")
}
do {
    let e=Effects(),s=make(e);begin(s,e);e.verified?(.success(()));s.update(.switchingPath)
    check(s.phase == .recovering && !e.calls.contains("stop"),"bounded handoff only after prior proof")
    s.update(.ready);e.fire(1.5)
    check(s.canRecheckInternet && !e.calls.contains("stop") && e.calls.filter{$0=="begin"}.count==1, "handoff resumes without route churn or stale green")
    s.retry();e.verified?(.success(()));s.update(.switchingPath);e.fire(1.5)
    check(s.cleanupUnverified && e.calls.last=="stop","prolonged handoff releases route")
    s.update(.ready);s.observedRestoration(of:"utun17");check(e.calls.last=="greet","restored routing requires a new relay proof")
}
do {
    let e=Effects(),s=make(e);begin(s,e);e.verified?(.success(()));s.suspend()
    s.observedRestoration(of:"utun17");check(s.phase == .recovering && e.calls.last=="stop","while asleep do not reactivate")
    s.wake();check(s.phase == .preparingRelay && e.calls.last=="greet","wake needs fresh proof")
    s.disconnect();s.suspend();s.wake();check(!s.wantsRoute,"wake cannot grant consent")
}
do {
    var t=0.0;let e=Effects();let s=NativeRouteSession(enabled:true,now:{t}){e}
    s.connect();s.update(.ready);e.greeted?(.success(()));t=11;e.prepared?(.installed)
    check(!e.calls.contains("begin") && s.phase == .failed,"elapsed wall time invalidates an old relay proof")
}
do {
    check(!NativeCanaryEvidence.permitsFallback(after:.attribution),"do not hide an off-route success via the fallback site")
    check(NativeCanaryEvidence.permitsFallback(after:.dns),"individual canary outage may use the fallback")
    let body=Data("<HTML>Expected Response</HTML>".utf8)
    check(NativeCanaryEvidence.failure(payload:body,marker:"expected response",sourceAttributed:true)==nil,"body + route evidence")
    check(NativeCanaryEvidence.failure(payload:body,marker:"expected response",sourceAttributed:false) == .attribution,"no fallback to ordinary Wi-Fi evidence")
    check(NativeCanaryEvidence.failure(payload:body,marker:"different",sourceAttributed:true) == .payload,"captive/wrong body")
    check(NativeCanaryEvidence.failure(payload:Data(repeating:65,count:32769),marker:"a",sourceAttributed:true) == .payload,"bounded body")
}
print("Native route orchestration: \(count) controlled checks passed.")
