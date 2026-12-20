import Foundation

/// The caller may use the public resolver only for explicitly disclosed public zones, with
/// a *complete* current split/search/supplemental domain inventory. No inventory = no export.
/// Devices' existing resolver paths remain separate; a rejection never asks this API to
/// try another resolver. There is deliberately no catch-all public setting.
public struct RelayDNSPolicy: Sendable {
    private let allowed, protected: [String]
    public enum Failure: Error { case policy, forbidden, malformed, mismatch, truncatedUpstream }
    private static let reserved = ["local", "localdomain", "localhost", "internal", "intranet", "lan",
                                  "corp", "home", "arpa", "onion", "ts.net", "invalid", "test",
                                  "example", "alt", "localnet"]
    public init(allowedPublicSuffixes: [String], protectedSuffixes: [String]?) throws {
        guard let protectedSuffixes, !allowedPublicSuffixes.isEmpty,
              allowedPublicSuffixes.count <= 128, protectedSuffixes.count <= 512 else { throw Failure.policy }
        func scope(_ value: String) throws -> String {
            var v = value.lowercased()
            if v.hasSuffix(".") { v.removeLast() }
            guard !v.isEmpty, v.utf8.count <= 253, v.split(separator: ".", omittingEmptySubsequences: false)
                .allSatisfy({ Self.validLabel(Array($0.utf8)) }) else { throw Failure.policy }
            return v
        }
        let allow = try allowedPublicSuffixes.map(scope)
        guard allow.allSatisfy({ $0.contains(".") }) else { throw Failure.policy }
        self.allowed = allow
        self.protected = try protectedSuffixes.map(scope) + Self.reserved
    }
    private static func validLabel(_ bytes: [UInt8]) -> Bool {
        (1...63).contains(bytes.count) && bytes.first != 45 && bytes.last != 45 &&
        bytes.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
    fileprivate static func word(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i+1]) }
    fileprivate static func question(_ b: [UInt8]) throws -> (name:String, type:Int, end:Int) {
        var i = 12, labels = [String]()
        while i < b.count && b[i] != 0 {
            let n = Int(b[i]); i += 1
            guard (1...63).contains(n), n <= b.count-i, i+n-12 < 255 else { throw Failure.malformed }
            let bytes = Array(b[i..<i+n]); guard validLabel(bytes) else { throw Failure.malformed }
            labels.append(String(decoding: bytes, as: UTF8.self).lowercased()); i += n
        }
        guard !labels.isEmpty, i + 5 <= b.count, word(b,i+3) == 1 else { throw Failure.malformed }
        return (labels.joined(separator:"."), word(b,i+1), i+5)
    }
    public func prepare(_ message: Data) throws -> RelayDNSQuery {
        guard (17...4096).contains(message.count) else { throw Failure.malformed }
        let b = Array(message)
        guard b[2] & 0xfe == 0, b[3] & 0xcf == 0, Self.word(b,4) == 1,
              Self.word(b,6) == 0, Self.word(b,8) == 0, Self.word(b,10) <= 1 else { throw Failure.malformed }
        let q = try Self.question(b)
        let matches: (String) -> Bool = { q.name == $0 || q.name.hasSuffix("." + $0) }
        guard [1,28].contains(q.type), q.name.contains("."), !q.name.allSatisfy({ $0.isNumber || $0 == "." }),
              !protected.contains(where:matches), allowed.contains(where:matches) else { throw Failure.forbidden }
        var outgoing = Array(b[..<q.end]), capacity = 512
        outgoing[0] = 0; outgoing[1] = 0
        if b[11] == 1 {
            let i = q.end
            guard i+11 <= b.count, b[i] == 0, Self.word(b,i+1) == 41, b[i+5] == 0,
                  b[i+6] == 0, b[i+7] & 0x7f == 0, b[i+8] == 0,
                  Self.word(b,i+9) == b.count-i-11 else { throw Failure.malformed }
            // Validate and strip every option (including client subnet, cookies and padding).
            var off = i+11
            while off < b.count {
                guard off+4 <= b.count else { throw Failure.malformed }
                let size = Self.word(b,off+2); off += 4
                guard size <= b.count-off else { throw Failure.malformed }; off += size
            }
            capacity = min(1232, max(512, Self.word(b,i+3)))
            outgoing += [0,0,41,UInt8(capacity>>8),UInt8(capacity&255),0,0,b[i+7]&128,0,0,0]
        } else if b.count != q.end { throw Failure.malformed }
        return .init(body:Data(outgoing),id:(b[0],b[1]),name:q.name,type:q.type,capacity:capacity,questionEnd:q.end)
    }
}

public struct RelayDNSQuery: Sendable {
    /// RFC 8484 POST body; DNS ID zero, no identifying EDNS options.
    public let body: Data
    fileprivate let id: (UInt8,UInt8), name:String, type:Int, capacity:Int, questionEnd:Int
    fileprivate init(body:Data,id:(UInt8,UInt8),name:String,type:Int,capacity:Int,questionEnd:Int) {
        self.body=body; self.id=id; self.name=name; self.type=type; self.capacity=capacity; self.questionEnd=questionEnd
    }
    /// DNS payload (no TCP length prefix). Negative replies and TTLs are preserved;
    /// no local cache. A large UDP reply is truncated to its question; a TCP retry
    /// returns the full message. A truncated upstream response is not a verified answer.
    public func answer(_ message:Data, forTCP:Bool) throws -> Data {
        typealias E = RelayDNSPolicy.Failure
        guard (17...65535).contains(message.count) else { throw E.malformed }
        var b=Array(message)
        guard b[0]==0 && b[1]==0, b[2]&0xf8 == 0x80 else { throw E.mismatch }
        guard b[2]&2==0 else { throw E.truncatedUpstream }
        guard RelayDNSPolicy.word(b,4)==1 else { throw E.mismatch }
        let q = try RelayDNSPolicy.question(b)
        guard q.name == name, q.type == type else { throw E.mismatch }
        var offset=q.end
        let records = [6,8,10].reduce(0) { $0+RelayDNSPolicy.word(b,$1) }
        guard records <= (b.count-offset)/11 else { throw E.malformed }
        func nameEnd(_ start:Int) throws -> Int {
            var p=start, consumed:Int?, hops=0, length=0
            while p < b.count && hops < 128 {
                let c=Int(b[p]); hops += 1
                if c==0 { return consumed ?? p+1 }
                if c&0xc0==0xc0 {
                    guard p+1<b.count else { throw E.malformed }
                    let ptr=(c&63)<<8|Int(b[p+1]); guard ptr>=12 && ptr<p else { throw E.malformed }
                    if consumed==nil {consumed=p+2}; p=ptr
                } else {
                    guard c<=63, p+1+c<=b.count else { throw E.malformed }
                    p += c+1; length += c+1; guard length<255 else { throw E.malformed }
                }
            }; throw E.malformed
        }
        for _ in 0..<records {
            offset=try nameEnd(offset)
            guard offset+10<=b.count else { throw E.malformed }
            let rrType=RelayDNSPolicy.word(b,offset), rrClass=RelayDNSPolicy.word(b,offset+2)
            let n=RelayDNSPolicy.word(b,offset+8); offset += 10
            guard n<=b.count-offset else { throw E.malformed }
            let end=offset+n
            if rrClass==1 {
                switch rrType {
                case 1: guard n==4 else { throw E.malformed }
                case 28: guard n==16 else { throw E.malformed }
                case 2,5,12: guard n>0, try nameEnd(offset)==end else { throw E.malformed }
                case 6:
                    let ns=try nameEnd(offset)
                    guard ns<end, try nameEnd(ns)+20==end else { throw E.malformed }
                default: break  // retain unknown opaque RDATA, e.g. an RRSIG
                }
            }
            offset=end
        }
        guard offset==b.count else { throw E.malformed }
        b[0]=id.0; b[1]=id.1
        // A client may randomize question letter case. The validated, uncompressed
        // question has identical length; restore its spelling without moving RR pointers.
        b.replaceSubrange(12..<q.end, with:body[12..<questionEnd])
        if !forTCP && b.count>capacity {
            var tc=Array(b[..<q.end]); tc[2]|=2; tc.replaceSubrange(6..<12,with:Array(repeating:0,count:6))
            return Data(tc)
        }
        return Data(b)
    }
}
