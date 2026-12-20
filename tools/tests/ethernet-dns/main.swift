import Foundation
#if canImport(Network)
import Network
#endif
var checks = 0
func ok(_ condition: @autoclosure () -> Bool, _ msg: String) { precondition(condition(), msg); checks += 1 }
func denied(_ msg: String, _ body: () throws -> Void) { do { try body(); fatalError(msg) } catch { checks += 1 } }
func wire(_ name: String, type: UInt8 = 1) -> Data {
    let labels = name.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
    return Data([0x42, 0x43, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0] + labels + [0, 0, type, 0, 1])
}
let allow = ["example.org", "example.net", "else.ts.net", "home.arpa", "foos.local"]
let policy = try RelayDNSPolicy(allowedPublicSuffixes: allow, protectedSuffixes: ["staff.example.org"])
let request = try policy.prepare(wire("www.example.org"))
ok(Array(request.body.prefix(2)) == [0, 0], "RFC 8484 wire ID zero")
let v6 = try policy.prepare(wire("v6.example.net", type: 28))
ok(v6.body.suffix(4) == Data([0,28,0,1]), "AAAA")
for name in ["else.ts.net","q.home.arpa","m.foos.local","intranet","x.staff.example.org","staff.example.org","evil-example.org","unlisted.example","1.0.0.127.in-addr.arpa"] {
    denied("must not forward restricted names") { _ = try policy.prepare(wire(name)) }
}
denied("unknown protected domains") { _ = try RelayDNSPolicy(allowedPublicSuffixes: allow,protectedSuffixes:nil) }
denied("unsafe catchall policy") { _ = try RelayDNSPolicy(allowedPublicSuffixes: [""],protectedSuffixes:[]) }
denied("ambiguous inventory") { _ = try RelayDNSPolicy(allowedPublicSuffixes: allow,protectedSuffixes:["."]) }
denied("wildcard inventory") { _ = try RelayDNSPolicy(allowedPublicSuffixes: allow,protectedSuffixes:["*.corp"]) }
var chained = wire("www.example.org"); chained[5] = 2
denied("multi-question") { _ = try policy.prepare(chained) }
var edns = wire("www.example.org"); edns[11] = 1; edns.append(contentsOf:[0,0,41,4,208,0,0,0,0,0,6,0,12,0,2,0,0])
let sanitized = try policy.prepare(edns)
ok(sanitized.body.count == wire("www.example.org").count + 11, "EDNS options stripped")
var response = request.body; response[2] = 0x81; response[3] = 0x80; response[7] = 1
response.append(contentsOf:[0xc0,12,0,1,0,1,0,0,0,60,0,4,203,0,113,1])
let full = try request.answer(response, forTCP: false)
ok(full[0] == 0x42 && full[1] == 0x43 && full.suffix(10) == response.suffix(10), "TTL/data and ID restored")
var negative = request.body; negative[2] = 0x81; negative[3] = 0x83
let nx = try request.answer(negative, forTCP: false); ok(nx[3] == 0x83, "NXDOMAIN preserved")
var nodata = negative; nodata[3] = 0x80
let noAnswer = try request.answer(nodata, forTCP: false); ok(noAnswer[7] == 0 && noAnswer[3] == 0x80,"NODATA preserved")
var bad = response; bad[0] = 1
denied("response ID mismatch") { _ = try request.answer(bad, forTCP: false) }
var wrong = response; wrong[14] ^= 1
denied("question mismatch") { _ = try request.answer(wrong, forTCP: false) }
denied("cut record") { _ = try request.answer(Data(response.dropLast()), forTCP: false) }
var loop = response; let start = request.body.count; loop[start+1] = UInt8(start)
denied("cyclic name") { _ = try request.answer(loop, forTCP: true) }
var large = request.body; large[2]=0x81;large[3]=0x80;large[7]=48
for _ in 0..<48 { large.append(contentsOf: response.suffix(16)) }
let tc = try request.answer(large, forTCP: false)
ok(tc.count == request.body.count && tc[2] & 2 != 0 && tc[7] == 0,"UDP size, TC")
var wrongRData = response; wrongRData.removeLast(); wrongRData[wrongRData.count-4]=3
denied("bad IPv4 RDATA size") { _ = try request.answer(wrongRData,forTCP:false) }
var missingName = response; missingName[request.body.count+3] = 5
denied("invalid CNAME RDATA") { _ = try request.answer(missingName,forTCP:false) }
var upstreamTC = response; upstreamTC[2]|=2
denied("upstream TC not verification") { _ = try request.answer(upstreamTC,forTCP:false) }
let mixed = try policy.prepare(wire("WWW.Example.Org"))
let restored = try mixed.answer(response,forTCP:false)
ok(restored[12..<request.body.count] == mixed.body[12..<request.body.count], "question spelling restored")
let tcp = try request.answer(large, forTCP: true);ok(tcp.count == large.count && tcp[7] == 48,"TCP returns full DNS message")
#if canImport(Network)
let config = try RelayDNSOverHTTPS.configuration(loopbackPort: 17890)
ok(config.proxyConfigurations.count == 1 && !config.proxyConfigurations[0].allowFailover,"SOCKSv5 only, failover off")
denied("zero relay port") { _ = try RelayDNSOverHTTPS.configuration(loopbackPort: 0) }
ok(config.urlCache == nil && config.httpCookieStorage == nil && config.urlCredentialStorage == nil,"no shared session state")
for (one,proxied,sameURL,peer,port,expected) in [
    (true,true,true,"127.0.0.1",17890,true),(false,true,true,"127.0.0.1",17890,false),
    (true,false,true,"127.0.0.1",17890,false),(true,true,false,"127.0.0.1",17890,false),
    (true,true,true,"198.51.100.10",17890,false),(true,true,true,"127.0.0.1",443,false),
    (true,true,true,"",17890,false)] {
    ok(RelayDNSProxyWitness.accepted(singleNetworkLoad:one,isProxy:proxied,correctURL:sameURL,
        peerAddress:peer,peerPort:port,ownedPort:17890)==expected,"proxy attribution")
}
#endif
print("passed \(checks) offline relay DNS assertions")
#if os(macOS)
Task { @MainActor in
    let lease=UUID(), port:UInt16=17890
    denied("reject refused lease before session creation") {
        _ = try RelayDNSOverHTTPS(consentedEndpoint:.cloudflarePrimary,policy:policy,authenticatedSession:lease,
            ownedLoopbackPort:port,isCurrent:{_,_ in false})
    }
    var stillOwned=true
    let client=try! RelayDNSOverHTTPS(consentedEndpoint:.cloudflareAlternate,policy:policy,authenticatedSession:lease,
        ownedLoopbackPort:port,isCurrent:{ key,p in stillOwned && key==lease && p==port })
    do { _ = try await client.answer(wire("secret.staff.example.org"), forTCP:false); fatalError("private query reached network") }
    catch RelayDNSPolicy.Failure.forbidden { checks += 1 } catch { fatalError("unexpected private outcome") }
    stillOwned=false
    do { _ = try await client.answer(wire("www.example.org"), forTCP:true); fatalError("stale lease") }
    catch RelayDNSOverHTTPS.Failure.missingLease { checks += 1 } catch { fatalError("unexpected ownership outcome") }
    stillOwned=true; client.invalidate()
    do { _ = try await client.answer(wire("www.example.org"), forTCP:false); fatalError("invalidated session reused") }
    catch RelayDNSOverHTTPS.Failure.missingLease { checks += 1 } catch { fatalError("unexpected cancellation outcome") }
    print("passed \(checks) total including real disabled/revoked client entry; no networking")
    exit(EXIT_SUCCESS)
}
dispatchMain()
#endif
