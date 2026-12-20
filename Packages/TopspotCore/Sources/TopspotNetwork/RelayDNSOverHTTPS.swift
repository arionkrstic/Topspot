#if os(macOS) && canImport(Network)
import Foundation
import Network
#if canImport(TopspotCore)
import TopspotCore
#endif

/// Opt-in Gate A client. Only the owner of a *currently authenticated* relay session
/// may supply the lease and its live revalidation function. Construct a new instance
/// for every session or split-DNS change; synchronously invalidate before releasing
/// ownership of its listener. No system resolver registration, lookup or routing.
@MainActor
public final class RelayDNSOverHTTPS {
    public enum Endpoint: String, CaseIterable, Sendable {
        case cloudflarePrimary = "https://1.1.1.1/dns-query"
        case cloudflareAlternate = "https://1.0.0.1/dns-query"
        public var disclosure: String { "Send selected public DNS questions to Cloudflare via the paired phone: " + rawValue }
    }
    public enum Failure: Error { case missingLease, badPort, busy, http, size, stale, proxyNotObserved, tls, timeout, transport }
    public struct Receipt: Sendable {
        public let payload: Data
        /// Category/counts only. Never persist the payload, question, IP or session key.
        public let sentBytes: Int, receivedBytes: Int, duration: Duration
    }
    public typealias LeaseCheck = @MainActor (UUID, UInt16) -> Bool
    private let lease: UUID, port:UInt16, endpoint:Endpoint, policy:RelayDNSPolicy, current:LeaseCheck
    private var requests:[UUID:URLSession] = [:], invalid = false
    public init(consentedEndpoint: Endpoint, policy:RelayDNSPolicy, authenticatedSession:UUID,
                ownedLoopbackPort:UInt16, isCurrent:@escaping LeaseCheck) throws {
        guard ownedLoopbackPort != 0 else { throw Failure.badPort }
        guard isCurrent(authenticatedSession,ownedLoopbackPort) else { throw Failure.missingLease }
        self.endpoint=consentedEndpoint; self.policy=policy; self.lease=authenticatedSession
        self.port=ownedLoopbackPort; self.current=isCurrent
    }
    public func invalidate() {
        invalid=true
        for session in requests.values { session.invalidateAndCancel() }
    }
    nonisolated public static func configuration(loopbackPort:UInt16) throws -> URLSessionConfiguration {
        guard loopbackPort != 0, let p=NWEndpoint.Port(rawValue:loopbackPort) else { throw Failure.badPort }
        var proxy=ProxyConfiguration(socksv5Proxy:.hostPort(host:.ipv4(.loopback),port:p))
        proxy.allowFailover=false
        let c=URLSessionConfiguration.ephemeral
        c.proxyConfigurations=[proxy]
        c.timeoutIntervalForRequest=5; c.timeoutIntervalForResource=8
        c.waitsForConnectivity=false; c.httpMaximumConnectionsPerHost=1
        c.urlCache=nil; c.urlCredentialStorage=nil; c.httpCookieStorage=nil
        c.httpShouldSetCookies=false; c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.tlsMinimumSupportedProtocolVersion = .TLSv12
        return c
    }
    /// forTCP refers to the requesting DNS client, not the HTTPS transport.
    public func answer(_ wire:Data, forTCP:Bool) async throws -> Receipt {
        guard !invalid, current(lease,port) else { throw Failure.missingLease }
        let q=try policy.prepare(wire)
        guard requests.count<8 else { throw Failure.busy }
        try Task.checkCancellation()
        let clock=ContinuousClock(), start=clock.now
        let c=try Self.configuration(loopbackPort:port)
        // Fixed IP-literal HTTPS URL: neither an OS DNS lookup nor a trust override
        // is needed. Platform TLS checks the chain and the IP SAN, not a Host header.
        var r=URLRequest(url:URL(string:endpoint.rawValue)!)
        r.httpMethod="POST"; r.httpBody=q.body
        for h in ["Accept","Content-Type"] { r.setValue("application/dns-message",forHTTPHeaderField:h) }
        r.setValue("no-cache, no-store",forHTTPHeaderField:"Cache-Control")
        r.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        let d=RelayDNSHTTPDelegate(url:r.url!, port:port)
        let session=URLSession(configuration:c,delegate:d,delegateQueue:nil)
        let key=UUID(); requests[key]=session
        defer { requests.removeValue(forKey:key); session.invalidateAndCancel() }
        let task=session.dataTask(with:r)
        let body=try await d.run(task)
        try Task.checkCancellation()
        guard !invalid, current(lease,port) else { throw Failure.missingLease }
        let validated=try q.answer(body,forTCP:forTCP)
        return Receipt(payload:validated,sentBytes:q.body.count,receivedBytes:body.count,duration:start.duration(to:clock.now))
    }
}

// A hard proxy configuration is the preventative control. This postcondition is
// additional evidence, not a way to prevent a leak after the fact. Absence of
// socket metrics fails closed; it cannot establish cellular egress on the phone.
public enum RelayDNSProxyWitness {
    public static func accepted(singleNetworkLoad: Bool, isProxy: Bool, correctURL: Bool,
                                peerAddress:String?, peerPort:Int?, ownedPort:Int) -> Bool {
        singleNetworkLoad && isProxy && correctURL && ownedPort>0 && ownedPort<=65535 &&
        peerPort==ownedPort && ["127.0.0.1","::ffff:127.0.0.1"].contains(peerAddress ?? "")
    }
}

private final class RelayDNSHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias F=RelayDNSOverHTTPS.Failure
    let url:URL, port:UInt16
    init(url:URL,port:UInt16){self.url=url;self.port=port}
    // Delegate callbacks are serialized by a separate default serial URLSession
    // delegate queue. Only completion installation/cancellation is cross-queue.
    private var payload=Data(), validHTTP=false, attributed=false, failure:F?
    private let lock=NSLock()
    private var continuation:CheckedContinuation<Data,Error>?
    private var terminal:Result<Data,Error>?
    func run(_ task:URLSessionDataTask) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let terminal { lock.unlock();continuation.resume(with:terminal);return }
                self.continuation=continuation; lock.unlock(); task.resume()
            }
        } onCancel: { self.finish(.failure(CancellationError())); task.cancel() }
    }
    private func finish(_ result:Result<Data,Error>){
        lock.lock(); guard terminal==nil else {lock.unlock();return}
        terminal=result; let c=continuation;continuation=nil;lock.unlock();c?.resume(with:result)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest, completionHandler:@escaping(URLRequest?)->Void) {
        failure = .http; completionHandler(nil)
    }
    func urlSession(_ s:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,
                    completionHandler:@escaping(URLSession.ResponseDisposition)->Void){
        guard let h=response as? HTTPURLResponse,h.url==url,h.statusCode==200,h.mimeType?.lowercased()=="application/dns-message"
        else{failure = .http;completionHandler(.cancel);return}
        if let age=h.value(forHTTPHeaderField:"Age"),Int(age.trimmingCharacters(in:.whitespaces)) != 0 {
            failure = .stale;completionHandler(.cancel);return
        }
        guard h.expectedContentLength<=65535 else{failure = .size;completionHandler(.cancel);return}
        validHTTP=true;completionHandler(.allow)
    }
    func urlSession(_ s:URLSession,dataTask:URLSessionDataTask,didReceive data:Data){
        guard failure==nil,validHTTP,data.count<=65535-payload.count else {failure = .size;dataTask.cancel();return}
        payload.append(data)
    }
    func urlSession(_ s:URLSession,task:URLSessionTask,didFinishCollecting metrics:URLSessionTaskMetrics){
        guard let m=metrics.transactionMetrics.first else{return}
        attributed=RelayDNSProxyWitness.accepted(singleNetworkLoad:metrics.transactionMetrics.count==1 && m.resourceFetchType == .networkLoad,
            isProxy:m.isProxyConnection,correctURL:m.request.url==url,peerAddress:m.remoteAddress,peerPort:m.remotePort,ownedPort:Int(port))
    }
    func urlSession(_ s:URLSession,task:URLSessionTask,didCompleteWithError error:Error?){
        if let failure {finish(.failure(failure));return}
        if let e=error as? URLError {
            switch e.code{
            case .cancelled:finish(.failure(CancellationError()))
            case .timedOut:finish(.failure(F.timeout))
            case .secureConnectionFailed,.serverCertificateUntrusted,.serverCertificateNotYetValid,.serverCertificateHasUnknownRoot,.serverCertificateHasBadDate:
                finish(.failure(F.tls))
            default:finish(.failure(F.transport))
            };return
        }
        guard error==nil,validHTTP else{finish(.failure(F.http));return}
        guard attributed else{finish(.failure(F.proxyNotObserved));return}
        finish(.success(payload))
    }
    // No custom trust challenge handling, redirects or retries on another route.
}
#endif
