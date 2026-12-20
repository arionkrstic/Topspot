// Read-only verification. No global proxy preferences, DNS changes, route commands,
// browsing history, credentials, or hand-crafted TLS. The relay check never names a host.
import Darwin
import Foundation
import Network
import TopspotCore

final class RouteGreeting {
    private var connection: NWConnection?
    private var result: ((Result<Void, NativeProbeFailure>) -> Void)?
    func start(_ result: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        self.result = result
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        guard let port = NWEndpoint.Port(rawValue: LocalProxy.defaultPort) else { return finish(.failure(.listener)) }
        let c = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, self.connection === c else { return }
            switch state {
            case .ready:
                c.send(content: Data([5, 1, 0]), completion: .contentProcessed { [weak self, weak c] error in
                    guard let self, let c, self.connection === c else { return }
                    guard error == nil else { return self.finish(.failure(.greetingWrite)) }
                    self.read(Data(), c)
                })
            case .failed, .cancelled: self.finish(.failure(.listener))
            default: break
            }
        }
        c.start(queue: .main)
    }
    private func read(_ prefix: Data, _ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 2-prefix.count) { [weak self, weak c] chunk, _, eof, error in
            guard let self, let c, self.connection === c else { return }
            guard error == nil, let chunk, !chunk.isEmpty else { return self.finish(.failure(.greetingReply)) }
            let reply = prefix + chunk
            if reply.count == 2 { return self.finish(reply == Data([5, 0]) ? .success(()) : .failure(.greetingReply)) }
            if eof || reply.count > 2 { return self.finish(.failure(.greetingReply)) }
            self.read(reply,c)
        }
    }
    private func finish(_ reply: Result<Void, NativeProbeFailure>) {
        let done = result; cancel(); done?(reply)
    }
    func cancel() { result=nil; connection?.stateUpdateHandler=nil; connection?.cancel(); connection=nil }
}

private enum InterfaceWitness {
    /// A duplicate address does not identify an interface. Only non-proxied OS transaction
    /// metrics using an address uniquely assigned to the named, live utun count.
    static func owns(_ source: String?, name: String, index: UInt32) -> Bool {
        guard let source, !source.contains("%"), index != 0 else { return false }
        var v4 = in_addr(); var v6 = in6_addr()
        let family: Int32
        if inet_pton(AF_INET, source, &v4) == 1 { family = AF_INET }
        else if inet_pton(AF_INET6, source, &v6) == 1 { family = AF_INET6 }
        else { return false }
        var raw: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&raw) == 0, let first=raw else { return false }
        defer { freeifaddrs(first) }
        var names = Set<String>()
        var it: UnsafeMutablePointer<ifaddrs>? = first
        while let row = it {
            it = row.pointee.ifa_next
            guard let a = row.pointee.ifa_addr, let n = row.pointee.ifa_name,
                  Int32(a.pointee.sa_family) == family else { continue }
            if family == AF_INET {
                let hit=a.withMemoryRebound(to: sockaddr_in.self, capacity: 1){$0.pointee.sin_addr.s_addr == v4.s_addr}
                if hit { names.insert(String(cString:n)) }
            } else {
                var actual=a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1){$0.pointee.sin6_addr}
                if memcmp(&actual,&v6,MemoryLayout<in6_addr>.size)==0 { names.insert(String(cString:n)) }
            }
        }
        return names == [name] && name.withCString { if_nametoindex($0) } == index
    }
}

final class RoutedHTTPS: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Canary {
        let url: URL, marker: String
    }
    private static let targets = [
        Canary(url: URL(string:"https://captive.apple.com/hotspot-detect.html")!, marker: "<title>success</title>"),
        Canary(url: URL(string:"https://example.org/")!, marker: "example domain")
    ]
    private let interface: String
    private let expectedIndex: UInt32
    private var result: ((Result<Void, NativeProbeFailure>) -> Void)?
    private var session: URLSession?
    private var target = 0
    private var payload = Data()
    private var attributed = false, successfulResponse = false
    private var failure: NativeProbeFailure?
    init(interface: String, index: UInt32) { self.interface = interface; expectedIndex = index }
    func start(_ completion: @escaping (Result<Void, NativeProbeFailure>) -> Void) {
        result=completion; attempt()
    }
    private func attempt() {
        payload=Data(); attributed=false; successfulResponse=false; failure=nil
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil; config.urlCredentialStorage=nil; config.httpCookieStorage=nil
        config.httpShouldSetCookies=false; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Inherit the ordinary system proxy policy. Never set an empty dictionary to
        // sidestep a managed proxy/PAC. A proxied response is insufficient route evidence.
        config.timeoutIntervalForResource=7; config.timeoutIntervalForRequest=5
        let s = URLSession(configuration: config, delegate:self, delegateQueue:.main)
        session=s; s.dataTask(with:Self.targets[target].url).resume()
    }
    func cancel() {
        result=nil; let s=session; session=nil; s?.invalidateAndCancel()
    }
    func urlSession(_ s:URLSession, task:URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest, completionHandler:@escaping(URLRequest?)->Void) {
        if s === session { failure = .response }; completionHandler(nil)
    }
    func urlSession(_ s:URLSession, dataTask:URLSessionDataTask, didReceive response:URLResponse,
                    completionHandler:@escaping(URLSession.ResponseDisposition)->Void) {
        guard s === session else { return completionHandler(.cancel) }
        successfulResponse = response.url==Self.targets[target].url && (response as? HTTPURLResponse)?.statusCode==200
        if !successfulResponse { failure = .response }
        completionHandler(successfulResponse ? .allow : .cancel)
    }
    func urlSession(_ s:URLSession, dataTask:URLSessionDataTask, didReceive data:Data) {
        guard s === session else { return }
        guard data.count<=32_768-payload.count else { failure = .payload; dataTask.cancel(); return }
        payload.append(data)
    }
    func urlSession(_ s:URLSession, task:URLSessionTask, didFinishCollecting metrics:URLSessionTaskMetrics) {
        guard s === session, metrics.transactionMetrics.count==1, let m=metrics.transactionMetrics.first else { return }
        attributed = m.resourceFetchType == .networkLoad && !m.isProxyConnection &&
            m.request.url==Self.targets[target].url && InterfaceWitness.owns(m.localAddress,name:interface,index:expectedIndex)
    }
    func urlSession(_ s:URLSession, task:URLSessionTask, didCompleteWithError error:Error?) {
        guard s === session else { return }
        session=nil; s.finishTasksAndInvalidate()
        let outcome: NativeProbeFailure?
        if let failure { outcome=failure }
        else if let error = error as NSError? {
            switch (error.domain,error.code) {
            case (NSURLErrorDomain,NSURLErrorCannotFindHost),(NSURLErrorDomain,NSURLErrorDNSLookupFailed): outcome = .dns
            case (NSURLErrorDomain,NSURLErrorTimedOut): outcome = .routeTimeout
            case (NSURLErrorDomain,NSURLErrorServerCertificateUntrusted),(NSURLErrorDomain,NSURLErrorSecureConnectionFailed),
                 (NSURLErrorDomain,NSURLErrorServerCertificateHasBadDate),(NSURLErrorDomain,NSURLErrorServerCertificateHasUnknownRoot),
                 (NSURLErrorDomain,NSURLErrorServerCertificateNotYetValid): outcome = .tls
            default: outcome = .transport
            }
        } else if !successfulResponse { outcome = .response }
        else {
            outcome = NativeCanaryEvidence.failure(payload: payload, marker: Self.targets[target].marker,
                                                   sourceAttributed: attributed)
        }
        if let outcome, NativeCanaryEvidence.permitsFallback(after: outcome), target+1<Self.targets.count {
            // Public services can fail independently. Never use a success on a second
            // host to erase an observed off-route or otherwise unattributable response.
            target += 1; attempt(); return
        }
        let done=result; result=nil
        if let outcome { done?(.failure(outcome)) } else { done?(.success(())) }
    }
}
