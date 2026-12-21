// Added for Topspot (2026-12-21): strict cellular-scoped system DNS resolver
// backed solely by public Apple `dnssd` `DNSServiceQueryRecord` bound to a
// validated nonzero cellular interface index. Never uses public fallback or
// default/local router sockets.
import Foundation
#if canImport(dnssd)
import dnssd
#endif

/// Transport framing for a redirected local DNS query.
enum CellularDNSTransport: Sendable, Equatable {
    case udp
    case tcp
}

/// Terminal result of a cellular-scoped DNS resolution request.
enum CellularDNSOutcome: Equatable, Sendable {
    /// Validated DNS wire response ready to return to the client.
    case response(Data)
    /// Input was not a valid DNS query (do not reflect or reply).
    case drop
    /// Query was cancelled (ticket cancelled or resolver closed).
    case cancelled
}

/// Allowlisted standard DNS record types with strict wire-format validators.
enum CellularDNSRecordType: UInt16, Sendable, CaseIterable {
    case a = 1
    case cname = 5
    case soa = 6
    case txt = 16
    case aaaa = 28
    case svcb = 64
    case https = 65
}

/// Standard DNS response codes emitted by `CellularDNS`.
enum CellularDNSRCode: UInt8, Sendable {
    case noError = 0
    case formError = 1
    case serverFailure = 2
    case nxDomain = 3
    case notImplemented = 4
    case refused = 5
}

/// Raw callback event produced by `DNSServiceQueryRecord` (or an offline fake).
enum CellularDNSRawEvent: Equatable, Sendable {
    case record(
        flags: UInt32,
        interfaceIndex: UInt32,
        fullname: String,
        rrtype: UInt16,
        rrclass: UInt16,
        rdata: Data,
        ttl: UInt32
    )
    case error(Int32, interfaceIndex: UInt32)
}

/// Handle to an active `DNSServiceQueryRecord` operation (confined to resolver queue).
protocol CellularDNSQueryHandle: AnyObject {
    func cancel()
}

/// Result of starting one cellular-scoped `DNSServiceQueryRecord`.
enum CellularQueryStart {
    case success(CellularDNSQueryHandle)
    case failure(Int32)
}

/// Seam for starting one cellular-scoped `DNSServiceQueryRecord` on `queue`.
typealias CellularDNSQueryStarter = (
    _ interfaceIndex: UInt32,
    _ fullname: String,
    _ rrtype: UInt16,
    _ rrclass: UInt16,
    _ queue: DispatchQueue,
    _ handler: @escaping (CellularDNSRawEvent) -> Void
) -> CellularQueryStart

/// Wire validation, framing, and policy rules for cellular-scoped system DNS.
enum CellularDNS {
    static let classIN: UInt16 = 1
    static let optType: UInt16 = 41
    static let maxQuerySize = 4096
    static let maxTCPMessageSize = 65_535
    static let defaultUDPMaxPayload = 512
    /// Clamped per DNS Flag Day 2020 to avoid IPv6/cellular UDP fragmentation.
    static let maxEDNSUDPResponseSize = 1232
    static let ednsTCPResponseSize: UInt16 = 4096
    static let maxNameWireLength = 255
    static let maxLabelLength = 63
    static let maxRDataLength = 16_384
    static let maxCNAMEChain = 8
    static let maxRecordsPerQuery = 64
    static let maxAccumulatedRDataBytes = 65_535
    static let defaultTimeout: TimeInterval = 5
    static let defaultMaxConcurrentQueries = 64
    static let maxTTL: UInt32 = 0x7FFF_FFFF

    enum Flags {
        static let moreComing: UInt32 = 0x1
        static let add: UInt32 = 0x2
    }

    enum ErrorCode {
        #if canImport(dnssd)
        static let noError = Int32(kDNSServiceErr_NoError)
        static let unknown = Int32(kDNSServiceErr_Unknown)
        static let noSuchName = Int32(kDNSServiceErr_NoSuchName)
        static let noSuchRecord = Int32(kDNSServiceErr_NoSuchRecord)
        static let refused = Int32(kDNSServiceErr_Refused)
        static let policyDenied = Int32(kDNSServiceErr_PolicyDenied)
        static let invalid = Int32(kDNSServiceErr_Invalid)
        static let badInterfaceIndex = Int32(kDNSServiceErr_BadInterfaceIndex)
        static let serviceNotRunning = Int32(kDNSServiceErr_ServiceNotRunning)
        #else
        static let noError: Int32 = 0
        static let unknown: Int32 = -65537
        static let noSuchName: Int32 = -65538
        static let noSuchRecord: Int32 = -65554
        static let refused: Int32 = -65553
        static let policyDenied: Int32 = -65570
        static let invalid: Int32 = -65549
        static let badInterfaceIndex: Int32 = -65552
        static let serviceNotRunning: Int32 = -65563
        #endif
    }

    struct ParsedQuery: Equatable, Sendable {
        let id: [UInt8]
        let rd: Bool
        let rawQuestion: Data
        let canonicalName: Data
        let presentationName: String
        let qtype: UInt16
        let qclass: UInt16
        let hasEDNS: Bool
        let ednsUDPSize: UInt16
    }

    enum QueryParseResult: Equatable, Sendable {
        case valid(ParsedQuery)
        case errorResponse(Data)
        case drop
    }

    struct ValidatedRecord: Equatable, Sendable {
        let canonicalOwner: Data
        let wireOwner: Data
        let rrtype: UInt16
        let rrclass: UInt16
        let ttl: UInt32
        let rdata: Data
    }

    /// Accepts strictly positive BSD interface indices, rejecting `0` (`Any`)
    /// and all high-bit negative sentinel values (`LocalOnly`, `P2P`, `BLE`, etc.).
    static func validatedInterfaceIndex(_ index: Int) -> UInt32? {
        guard index > 0, index <= Int(Int32.max) else { return nil }
        return UInt32(index)
    }

    static func isValidInterfaceIndex(_ index: UInt32) -> Bool {
        index > 0 && index <= UInt32(Int32.max)
    }

    private static func word(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) << 8 | UInt16(b[i + 1])
    }

    /// Parses a strictly uncompressed wire-format DNS name (no compression pointers allowed).
    static func parseWireName(_ bytes: [UInt8], at start: Int, maxTotal: Int = maxNameWireLength) -> (labels: [[UInt8]], nextOffset: Int)? {
        guard start >= 0, start < bytes.count else { return nil }
        var i = start
        var labels: [[UInt8]] = []
        var consumed = 0
        while true {
            guard i < bytes.count else { return nil }
            let length = Int(bytes[i])
            if length == 0 {
                consumed += 1
                guard consumed <= maxTotal else { return nil }
                return (labels, i + 1)
            }
            // Reject compression pointers (0xC0) and extended label types (0x40, 0x80).
            guard (length & 0xC0) == 0, length <= maxLabelLength else { return nil }
            consumed += 1 + length
            guard consumed <= maxTotal, i + 1 + length <= bytes.count else { return nil }
            labels.append(Array(bytes[(i + 1)..<(i + 1 + length)]))
            i += 1 + length
        }
    }

    /// Canonical lowercase uncompressed wire format used for comparisons and deduplication.
    static func canonicalWireName(from labels: [[UInt8]]) -> Data {
        var out = Data()
        for label in labels {
            out.append(UInt8(label.count))
            for byte in label {
                if byte >= 0x41 && byte <= 0x5A {
                    out.append(byte + 0x20)
                } else {
                    out.append(byte)
                }
            }
        }
        out.append(0)
        return out
    }

    /// Formats labels into an escaped FQDN presentation name ending in `.` (root is `"."`).
    /// Rejects NUL, whitespace, control characters, and non-ASCII bytes.
    static func formatPresentationName(labels: [[UInt8]]) -> String? {
        guard !labels.isEmpty else { return "." }
        var wireBytes = 1
        var parts: [String] = []
        parts.reserveCapacity(labels.count)
        for label in labels {
            guard !label.isEmpty, label.count <= maxLabelLength else { return nil }
            wireBytes += 1 + label.count
            guard wireBytes <= maxNameWireLength else { return nil }
            var part = ""
            part.reserveCapacity(label.count)
            for byte in label {
                guard byte >= 0x21 && byte <= 0x7E else { return nil }
                if byte == 0x2E || byte == 0x5C {
                    part.append("\\")
                }
                part.append(Character(UnicodeScalar(byte)))
            }
            parts.append(part)
        }
        return parts.joined(separator: ".") + "."
    }

    /// Parses a presentation-format DNS name returned by `dnssd` into uncompressed wire bytes.
    static func parsePresentationName(_ text: String) -> [UInt8]? {
        guard !text.isEmpty else { return nil }
        if text == "." { return [0] }
        let input = Array(text.utf8)
        var i = 0
        var labels: [[UInt8]] = []
        var current: [UInt8] = []
        var wireBytes = 1

        func finishLabel() -> Bool {
            guard !current.isEmpty, current.count <= maxLabelLength else { return false }
            wireBytes += 1 + current.count
            guard wireBytes <= maxNameWireLength else { return false }
            labels.append(current)
            current.removeAll(keepingCapacity: true)
            return true
        }

        while i < input.count {
            let byte = input[i]
            if byte == 0x5C { // '\'
                i += 1
                guard i < input.count else { return nil }
                let next = input[i]
                if next >= 0x30 && next <= 0x39 {
                    guard i + 2 < input.count else { return nil }
                    let d1 = input[i + 1], d2 = input[i + 2]
                    guard d1 >= 0x30 && d1 <= 0x39, d2 >= 0x30 && d2 <= 0x39 else { return nil }
                    let value = Int(next - 0x30) * 100 + Int(d1 - 0x30) * 10 + Int(d2 - 0x30)
                    guard value <= 255 else { return nil }
                    current.append(UInt8(value))
                    i += 3
                } else {
                    guard next >= 0x21 && next <= 0x7E else { return nil }
                    current.append(next)
                    i += 1
                }
                guard current.count <= maxLabelLength else { return nil }
            } else if byte == 0x2E { // '.'
                guard finishLabel() else { return nil }
                i += 1
                if i == input.count { break } // trailing FQDN dot
            } else {
                guard byte >= 0x21 && byte <= 0x7E else { return nil }
                current.append(byte)
                guard current.count <= maxLabelLength else { return nil }
                i += 1
            }
        }
        if !current.isEmpty {
            guard finishLabel() else { return nil }
        }
        guard !labels.isEmpty else { return nil }
        var wire: [UInt8] = []
        wire.reserveCapacity(wireBytes)
        for label in labels {
            wire.append(UInt8(label.count))
            wire.append(contentsOf: label)
        }
        wire.append(0)
        return wire
    }

    /// Rejects mDNS, localhost, private suffixes, reverse-lookup zones, and IP literals
    /// that resolve to local/private space. Root (`[]`) is allowed.
    static func isBlockedDomain(labels: [[UInt8]]) -> Bool {
        guard !labels.isEmpty else { return false }
        let lowerParts: [String] = labels.compactMap { label in
            guard label.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
            let lowered = label.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 + 0x20) : $0 }
            return String(decoding: lowered, as: UTF8.self)
        }
        guard lowerParts.count == labels.count else { return true }
        let name = lowerParts.joined(separator: ".")
        if name == "localhost" || name.hasSuffix(".localhost")
            || name == "local" || name.hasSuffix(".local")
            || name == "home.arpa" || name.hasSuffix(".home.arpa")
            || name == "internal" || name.hasSuffix(".internal")
            || name == "localdomain" || name.hasSuffix(".localdomain")
            || name == "in-addr.arpa" || name.hasSuffix(".in-addr.arpa")
            || name == "ip6.arpa" || name.hasSuffix(".ip6.arpa") {
            return true
        }
        return SOCKS5.Address.isLocal(.name(name, nil))
    }

    /// Validates a single EDNS(0) OPT record consuming `bytes[start...]` exactly.
    private static func parseEDNS(_ bytes: [UInt8], at start: Int) -> UInt16? {
        guard start + 11 <= bytes.count else { return nil }
        guard bytes[start] == 0 else { return nil } // OPT owner name must be root
        guard word(bytes, start + 1) == optType else { return nil }
        let udpSize = word(bytes, start + 3)
        let extRCODE = bytes[start + 5]
        let version = bytes[start + 6]
        let rdlen = Int(word(bytes, start + 9))
        let optStart = start + 11
        guard optStart + rdlen == bytes.count else { return nil }
        guard extRCODE == 0, version == 0 else { return nil }
        // Validate EDNS option TLV framing inside OPT RDATA.
        var i = optStart
        while i < bytes.count {
            guard i + 4 <= bytes.count else { return nil }
            let optionLen = Int(word(bytes, i + 2))
            i += 4
            guard i + optionLen <= bytes.count else { return nil }
            i += optionLen
        }
        return udpSize
    }

    /// Strict header + single-question + optional EDNS(0) parser shared with `DNSRedirect.refusal(for:)`.
    static func parseQuestionForRefusal(_ data: Data) -> (id: [UInt8], rd: Bool, rawQuestion: Data)? {
        guard data.count >= 12, data.count <= maxQuerySize else { return nil }
        let b = [UInt8](data)
        // QR=0, OPCODE=0, TC=0, Z=0, RCODE=0, QD=1, AN=0, NS=0, AR in {0, 1}.
        guard (b[2] & 0xFA) == 0, (b[3] & 0x4F) == 0 else { return nil }
        guard word(b, 4) == 1, word(b, 6) == 0, word(b, 8) == 0 else { return nil }
        let arcount = word(b, 10)
        guard arcount <= 1 else { return nil }
        guard let parsedName = parseWireName(b, at: 12) else { return nil }
        let qEnd = parsedName.nextOffset + 4
        guard qEnd <= b.count else { return nil }
        if arcount == 0 {
            guard qEnd == b.count else { return nil }
        } else {
            guard parseEDNS(b, at: qEnd) != nil else { return nil }
        }
        return (id: [b[0], b[1]], rd: (b[2] & 0x01) != 0, rawQuestion: Data(b[12..<qEnd]))
    }

    /// Validates an incoming DNS query before any cellular `DNSServiceQueryRecord` call.
    static func parseQuery(_ data: Data, transport: CellularDNSTransport = .udp) -> QueryParseResult {
        guard data.count >= 12, data.count <= maxQuerySize else { return .drop }
        let b = [UInt8](data)
        // QR=0, OPCODE=0, TC=0, Z=0, RCODE=0, QD=1, AN=0, NS=0.
        guard (b[2] & 0xFA) == 0, (b[3] & 0x4F) == 0 else { return .drop }
        guard word(b, 4) == 1, word(b, 6) == 0, word(b, 8) == 0 else { return .drop }
        let arcount = word(b, 10)
        guard let parsedName = parseWireName(b, at: 12) else { return .drop }
        let qEnd = parsedName.nextOffset + 4
        guard qEnd <= b.count else { return .drop }

        let id: [UInt8] = [b[0], b[1]]
        let rd = (b[2] & 0x01) != 0
        let rawQuestion = Data(b[12..<qEnd])
        let qtype = word(b, parsedName.nextOffset)
        let qclass = word(b, parsedName.nextOffset + 2)

        let hasEDNS: Bool
        let ednsUDPSize: UInt16
        if arcount == 0 {
            guard qEnd == b.count else { return .drop }
            hasEDNS = false
            ednsUDPSize = 0
        } else if arcount == 1 {
            guard let size = parseEDNS(b, at: qEnd) else {
                return .errorResponse(errorPacket(id: id, rd: rd, rawQuestion: rawQuestion, rcode: .formError, hasEDNS: false, transport: transport))
            }
            hasEDNS = true
            ednsUDPSize = size
        } else {
            return .errorResponse(errorPacket(id: id, rd: rd, rawQuestion: rawQuestion, rcode: .formError, hasEDNS: false, transport: transport))
        }

        guard qclass == classIN, CellularDNSRecordType(rawValue: qtype) != nil else {
            return .errorResponse(errorPacket(id: id, rd: rd, rawQuestion: rawQuestion, rcode: .notImplemented, hasEDNS: hasEDNS, transport: transport))
        }
        guard !isBlockedDomain(labels: parsedName.labels),
              let presentation = formatPresentationName(labels: parsedName.labels) else {
            return .errorResponse(errorPacket(id: id, rd: rd, rawQuestion: rawQuestion, rcode: .refused, hasEDNS: hasEDNS, transport: transport))
        }

        let canonical = canonicalWireName(from: parsedName.labels)
        return .valid(ParsedQuery(
            id: id,
            rd: rd,
            rawQuestion: rawQuestion,
            canonicalName: canonical,
            presentationName: presentation,
            qtype: qtype,
            qclass: qclass,
            hasEDNS: hasEDNS,
            ednsUDPSize: ednsUDPSize
        ))
    }

    /// Strict standalone RDATA validator (no compression pointers permitted anywhere).
    static func validateRData(rrtype: UInt16, rdata: Data) -> Bool {
        guard rdata.count <= maxRDataLength, let type = CellularDNSRecordType(rawValue: rrtype) else {
            return false
        }
        let b = [UInt8](rdata)
        switch type {
        case .a:
            return b.count == 4 && !SOCKS5.Address.isLocalV4(b)
        case .aaaa:
            return b.count == 16 && !SOCKS5.Address.isLocalV6(b)
        case .cname:
            guard let name = parseWireName(b, at: 0), name.nextOffset == b.count, !name.labels.isEmpty else {
                return false
            }
            return !isBlockedDomain(labels: name.labels)
        case .soa:
            guard let mname = parseWireName(b, at: 0),
                  let rname = parseWireName(b, at: mname.nextOffset),
                  rname.nextOffset + 20 == b.count else {
                return false
            }
            return true
        case .txt:
            guard !b.isEmpty else { return false }
            var i = 0
            while i < b.count {
                let len = Int(b[i])
                i += 1 + len
                guard i <= b.count else { return false }
            }
            return i == b.count
        case .svcb, .https:
            return validateSVCB(b)
        }
    }

    /// Validates RFC 9460 SVCB/HTTPS wire format, strictly ascending SvcParamKeys,
    /// and non-local address hints / alias targets.
    private static func validateSVCB(_ b: [UInt8]) -> Bool {
        guard b.count >= 3 else { return false }
        guard let target = parseWireName(b, at: 2) else { return false }
        if !target.labels.isEmpty && isBlockedDomain(labels: target.labels) {
            return false
        }
        var i = target.nextOffset
        var previousKey: UInt16?
        while i < b.count {
            guard i + 4 <= b.count else { return false }
            let key = word(b, i)
            let vlen = Int(word(b, i + 2))
            i += 4
            if let previousKey, key <= previousKey { return false }
            previousKey = key
            guard i + vlen <= b.count else { return false }
            let vStart = i
            let vEnd = i + vlen
            switch key {
            case 0: // mandatory
                guard vlen > 0, vlen % 2 == 0 else { return false }
                var prevMandatory: UInt16?
                var j = vStart
                while j < vEnd {
                    let m = word(b, j)
                    guard m != 0 else { return false }
                    if let prevMandatory, m <= prevMandatory { return false }
                    prevMandatory = m
                    j += 2
                }
            case 1: // alpn
                guard vlen > 0 else { return false }
                var j = vStart
                while j < vEnd {
                    let slen = Int(b[j])
                    guard slen >= 1 else { return false }
                    j += 1 + slen
                    guard j <= vEnd else { return false }
                }
            case 2: // no-default-alpn
                guard vlen == 0 else { return false }
            case 3: // port
                guard vlen == 2 else { return false }
            case 4: // ipv4hint
                guard vlen > 0, vlen % 4 == 0 else { return false }
                var j = vStart
                while j < vEnd {
                    if SOCKS5.Address.isLocalV4(Array(b[j..<(j + 4)])) { return false }
                    j += 4
                }
            case 6: // ipv6hint
                guard vlen > 0, vlen % 16 == 0 else { return false }
                var j = vStart
                while j < vEnd {
                    if SOCKS5.Address.isLocalV6(Array(b[j..<(j + 16)])) { return false }
                    j += 16
                }
            default:
                break
            }
            i = vEnd
        }
        return i == b.count
    }

    /// Validates that `records` form one acyclic CNAME chain from `query.canonicalName`
    /// ending at matching `query.qtype` records (or empty for `negative == true`), with no
    /// conflicting CNAME+data owners and no stray records.
    static func assembleAnswerChain(query: ParsedQuery, records: [ValidatedRecord], negative: Bool = false) -> [ValidatedRecord]? {
        if records.isEmpty {
            return negative ? [] : nil
        }
        var current = query.canonicalName
        var visited: Set<Data> = [current]
        var ordered: [ValidatedRecord] = []
        let cnameType = CellularDNSRecordType.cname.rawValue

        if query.qtype == cnameType {
            let matching = records.filter { $0.canonicalOwner == current && $0.rrtype == cnameType }
            guard matching.count == 1, records.count == 1 else { return nil }
            return matching
        }

        var hops = 0
        while true {
            let atCurrent = records.filter { $0.canonicalOwner == current }
            let cnamesAtCurrent = atCurrent.filter { $0.rrtype == cnameType }
            let nonCnamesAtCurrent = atCurrent.filter { $0.rrtype != cnameType }
            if !cnamesAtCurrent.isEmpty {
                guard cnamesAtCurrent.count == 1, nonCnamesAtCurrent.isEmpty, hops < maxCNAMEChain else {
                    return nil
                }
                let cname = cnamesAtCurrent[0]
                guard let target = parseWireName([UInt8](cname.rdata), at: 0),
                      target.nextOffset == cname.rdata.count,
                      !target.labels.isEmpty,
                      !isBlockedDomain(labels: target.labels) else {
                    return nil
                }
                let canonicalTarget = canonicalWireName(from: target.labels)
                guard visited.insert(canonicalTarget).inserted else { return nil }
                ordered.append(cname)
                current = canonicalTarget
                hops += 1
                continue
            }
            guard nonCnamesAtCurrent.allSatisfy({ $0.rrtype == query.qtype }) else {
                return nil
            }
            ordered.append(contentsOf: nonCnamesAtCurrent)
            break
        }

        guard ordered.count == records.count else { return nil }
        if !negative && !ordered.contains(where: { $0.rrtype == query.qtype }) {
            return nil
        }
        return ordered
    }

    private static func minimalOPTRecord(udpPayloadSize: UInt16) -> [UInt8] {
        [0, 0, 41, UInt8(udpPayloadSize >> 8), UInt8(udpPayloadSize & 0xFF), 0, 0, 0, 0, 0, 0]
    }

    private static func errorPacket(
        id: [UInt8],
        rd: Bool,
        rawQuestion: Data,
        rcode: CellularDNSRCode,
        hasEDNS: Bool,
        transport: CellularDNSTransport
    ) -> Data {
        let dummy = ParsedQuery(
            id: id,
            rd: rd,
            rawQuestion: rawQuestion,
            canonicalName: Data([0]),
            presentationName: ".",
            qtype: 0,
            qclass: classIN,
            hasEDNS: hasEDNS,
            ednsUDPSize: hasEDNS ? UInt16(maxEDNSUDPResponseSize) : 0
        )
        return buildResponse(for: dummy, rcode: rcode, answers: [], recursionAvailable: false, transport: transport)
    }

    /// Encodes a DNS response preserving transaction ID, RD bit, and exact raw question bytes.
    /// Answer owner names are emitted uncompressed. Oversized UDP replies emit TC=1, ANCOUNT=0.
    static func buildResponse(
        for query: ParsedQuery,
        rcode: CellularDNSRCode,
        answers: [ValidatedRecord],
        recursionAvailable: Bool,
        transport: CellularDNSTransport
    ) -> Data {
        let budget: Int
        let optPayloadSize: UInt16
        switch transport {
        case .udp:
            if query.hasEDNS {
                budget = min(max(Int(query.ednsUDPSize), defaultUDPMaxPayload), maxEDNSUDPResponseSize)
            } else {
                budget = defaultUDPMaxPayload
            }
            optPayloadSize = UInt16(maxEDNSUDPResponseSize)
        case .tcp:
            budget = maxTCPMessageSize
            optPayloadSize = ednsTCPResponseSize
        }

        let optBytes = query.hasEDNS ? minimalOPTRecord(udpPayloadSize: optPayloadSize) : []
        var answerBytes = Data()
        for rr in answers {
            let ttl = min(rr.ttl, maxTTL)
            answerBytes.append(rr.wireOwner)
            answerBytes.append(UInt8(rr.rrtype >> 8))
            answerBytes.append(UInt8(rr.rrtype & 0xFF))
            answerBytes.append(UInt8(rr.rrclass >> 8))
            answerBytes.append(UInt8(rr.rrclass & 0xFF))
            answerBytes.append(UInt8((ttl >> 24) & 0xFF))
            answerBytes.append(UInt8((ttl >> 16) & 0xFF))
            answerBytes.append(UInt8((ttl >> 8) & 0xFF))
            answerBytes.append(UInt8(ttl & 0xFF))
            answerBytes.append(UInt8(rr.rdata.count >> 8))
            answerBytes.append(UInt8(rr.rdata.count & 0xFF))
            answerBytes.append(rr.rdata)
        }

        let fullLength = 12 + query.rawQuestion.count + answerBytes.count + optBytes.count
        if fullLength <= budget && answers.count <= Int(UInt16.max) {
            var out = Data(capacity: fullLength)
            out.append(contentsOf: query.id)
            out.append(0x80 | (query.rd ? 0x01 : 0x00))
            out.append((recursionAvailable ? 0x80 : 0x00) | rcode.rawValue)
            out.append(contentsOf: [0, 1]) // QDCOUNT = 1
            out.append(UInt8(answers.count >> 8))
            out.append(UInt8(answers.count & 0xFF))
            out.append(contentsOf: [0, 0]) // NSCOUNT = 0
            out.append(contentsOf: optBytes.isEmpty ? [0, 0] : [0, 1])
            out.append(query.rawQuestion)
            out.append(answerBytes)
            out.append(contentsOf: optBytes)
            return out
        }

        let includeOPT = !optBytes.isEmpty && (12 + query.rawQuestion.count + optBytes.count <= budget)
        let truncated = transport == .udp
        let finalRCode: CellularDNSRCode = truncated ? rcode : .serverFailure
        var out = Data(capacity: 12 + query.rawQuestion.count + (includeOPT ? optBytes.count : 0))
        out.append(contentsOf: query.id)
        out.append(0x80 | (truncated ? 0x02 : 0x00) | (query.rd ? 0x01 : 0x00))
        out.append((recursionAvailable ? 0x80 : 0x00) | finalRCode.rawValue)
        out.append(contentsOf: [0, 1, 0, 0, 0, 0]) // QD=1, AN=0, NS=0
        out.append(contentsOf: includeOPT ? [0, 1] : [0, 0])
        out.append(query.rawQuestion)
        if includeOPT { out.append(contentsOf: optBytes) }
        return out
    }

    static func frameTCP(_ message: Data) -> Data? {
        guard !message.isEmpty, message.count <= maxTCPMessageSize else { return nil }
        var out = Data(capacity: 2 + message.count)
        out.append(UInt8(message.count >> 8))
        out.append(UInt8(message.count & 0xFF))
        out.append(message)
        return out
    }

    static func parseTCPFrameLength(_ header: Data) -> Int? {
        guard header.count == 2 else { return nil }
        let b = [UInt8](header)
        let length = Int(b[0]) << 8 | Int(b[1])
        guard length > 0, length <= maxQuerySize else { return nil }
        return length
    }
}

/// Thread-safe, idempotent cancellation handle for one queued or active DNS lookup.
final class CellularDNSTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    static let inactive = CellularDNSTicket(initiallyCancelled: true)

    init(initiallyCancelled: Bool = false) {
        self.cancelled = initiallyCancelled
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func attachCancel(_ action: @escaping () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            action()
            return
        }
        onCancel = action
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }
}

/// Executes bounded cellular-scoped `DNSServiceQueryRecord` requests confined to one serial queue.
final class CellularDNSResolver: @unchecked Sendable {
    private final class ActiveQuery {
        let token: UInt64
        let interfaceIndex: UInt32
        let parsed: CellularDNS.ParsedQuery
        let transport: CellularDNSTransport
        let completionQueue: DispatchQueue
        let completion: @Sendable (CellularDNSOutcome) -> Void
        var handle: CellularDNSQueryHandle?
        var timer: DispatchSourceTimer?
        var records: [CellularDNS.ValidatedRecord] = []
        var rdataBytes = 0

        init(
            token: UInt64,
            interfaceIndex: UInt32,
            parsed: CellularDNS.ParsedQuery,
            transport: CellularDNSTransport,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (CellularDNSOutcome) -> Void
        ) {
            self.token = token
            self.interfaceIndex = interfaceIndex
            self.parsed = parsed
            self.transport = transport
            self.completionQueue = completionQueue
            self.completion = completion
        }
    }

    private let queue = DispatchQueue(label: "\(PassthroughProtocol.identifier).cellular-dns")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let timeout: TimeInterval
    private let maxConcurrentQueries: Int
    private let starter: CellularDNSQueryStarter
    private var inFlight: [UInt64: ActiveQuery] = [:]
    private var nextToken: UInt64 = 0
    private var closed = false

    init(
        timeout: TimeInterval = CellularDNS.defaultTimeout,
        maxConcurrentQueries: Int = CellularDNS.defaultMaxConcurrentQueries,
        starter: @escaping CellularDNSQueryStarter = CellularDNSResolver.systemStarter
    ) {
        self.timeout = timeout.isFinite ? max(0.01, min(timeout, 30)) : CellularDNS.defaultTimeout
        self.maxConcurrentQueries = max(1, maxConcurrentQueries)
        self.starter = starter
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            closeOnQueue()
        } else {
            let remaining = inFlight
            if !remaining.isEmpty {
                queue.async { [queue] in
                    _ = queue
                    for active in remaining.values {
                        active.timer?.cancel(); active.timer = nil
                        active.handle?.cancel(); active.handle = nil
                    }
                }
            }
        }
    }

    var inFlightCount: Int {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return inFlight.count
        }
        return queue.sync { inFlight.count }
    }

    func reopen() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            closed = false
            return
        }
        queue.sync { closed = false }
    }

    func close() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            closeOnQueue()
            return
        }
        queue.sync { closeOnQueue() }
    }

    private func closeOnQueue() {
        closed = true
        let activeQueries = Array(inFlight.values)
        inFlight.removeAll()
        for active in activeQueries {
            active.timer?.cancel(); active.timer = nil
            active.handle?.cancel(); active.handle = nil
            let completion = active.completion
            active.completionQueue.async { completion(.cancelled) }
        }
    }

    /// Fails closed any in-flight queries bound to a retired cellular interface index,
    /// leaving queries on newer interfaces intact.
    func cancelQueries(forInterface interfaceIndex: UInt32, rcode: CellularDNSRCode) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            let tokens = self.inFlight.compactMap { token, active in
                active.interfaceIndex == interfaceIndex ? token : nil
            }
            for token in tokens {
                self.finish(token: token, rcode: rcode, answers: [], recursionAvailable: false)
            }
        }
    }

    @discardableResult
    func resolve(
        query: Data,
        transport: CellularDNSTransport,
        interfaceIndex: UInt32,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (CellularDNSOutcome) -> Void
    ) -> CellularDNSTicket {
        guard CellularDNS.isValidInterfaceIndex(interfaceIndex) else {
            let outcome: CellularDNSOutcome
            if let refusal = DNSRedirect.refusal(for: query) {
                outcome = .response(refusal)
            } else {
                outcome = .drop
            }
            completionQueue.async { completion(outcome) }
            return .inactive
        }

        let parsed: CellularDNS.ParsedQuery
        switch CellularDNS.parseQuery(query, transport: transport) {
        case .valid(let valid):
            parsed = valid
        case .errorResponse(let response):
            completionQueue.async { completion(.response(response)) }
            return .inactive
        case .drop:
            completionQueue.async { completion(.drop) }
            return .inactive
        }

        let ticket = CellularDNSTicket()
        queue.async { [weak self] in
            guard let self else {
                completionQueue.async { completion(.cancelled) }
                return
            }
            guard !self.closed, !ticket.isCancelled else {
                completionQueue.async { completion(.cancelled) }
                return
            }
            guard self.inFlight.count < self.maxConcurrentQueries else {
                let servfail = CellularDNS.buildResponse(for: parsed, rcode: .serverFailure, answers: [], recursionAvailable: false, transport: transport)
                completionQueue.async { completion(.response(servfail)) }
                return
            }

            self.nextToken &+= 1
            let token = self.nextToken
            let active = ActiveQuery(
                token: token,
                interfaceIndex: interfaceIndex,
                parsed: parsed,
                transport: transport,
                completionQueue: completionQueue,
                completion: completion
            )
            self.inFlight[token] = active

            ticket.attachCancel { [weak self] in
                self?.queue.async {
                    self?.cancelQuery(token: token)
                }
            }

            let startResult = self.starter(
                interfaceIndex,
                parsed.presentationName,
                parsed.qtype,
                parsed.qclass,
                self.queue
            ) { [weak self] event in
                self?.handleEvent(event, token: token)
            }

            switch startResult {
            case .failure(let errorCode):
                guard self.inFlight[token] != nil else { return }
                let rcode = Self.rcode(for: errorCode)
                self.finish(token: token, rcode: rcode, answers: [], recursionAvailable: rcode == .noError || rcode == .nxDomain)
            case .success(let handle):
                guard let current = self.inFlight[token], !self.closed, !ticket.isCancelled else {
                    handle.cancel()
                    return
                }
                current.handle = handle
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + self.timeout)
                timer.setEventHandler { [weak self] in
                    self?.handleTimeout(token: token)
                }
                timer.resume()
                current.timer = timer
            }
        }
        return ticket
    }

    private func cancelQuery(token: UInt64) {
        guard let active = inFlight.removeValue(forKey: token) else { return }
        active.timer?.cancel(); active.timer = nil
        active.handle?.cancel(); active.handle = nil
        let completion = active.completion
        active.completionQueue.async { completion(.cancelled) }
    }

    private func handleTimeout(token: UInt64) {
        guard !closed, inFlight[token] != nil else { return }
        finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
    }

    private func finish(token: UInt64, rcode: CellularDNSRCode, answers: [CellularDNS.ValidatedRecord], recursionAvailable: Bool) {
        guard let active = inFlight.removeValue(forKey: token) else { return }
        active.timer?.cancel(); active.timer = nil
        active.handle?.cancel(); active.handle = nil
        let response = CellularDNS.buildResponse(
            for: active.parsed,
            rcode: rcode,
            answers: answers,
            recursionAvailable: recursionAvailable,
            transport: active.transport
        )
        let completion = active.completion
        active.completionQueue.async { completion(.response(response)) }
    }

    private static func rcode(for errorCode: Int32) -> CellularDNSRCode {
        switch errorCode {
        case CellularDNS.ErrorCode.noSuchRecord:
            return .noError
        case CellularDNS.ErrorCode.noSuchName:
            return .nxDomain
        case CellularDNS.ErrorCode.refused, CellularDNS.ErrorCode.policyDenied:
            return .refused
        default:
            return .serverFailure
        }
    }

    private func handleEvent(_ event: CellularDNSRawEvent, token: UInt64) {
        guard !closed, let active = inFlight[token] else { return }
        switch event {
        case .error(let errorCode, let callbackInterfaceIndex):
            guard callbackInterfaceIndex == 0 || callbackInterfaceIndex == active.interfaceIndex else {
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                return
            }
            let rcode = Self.rcode(for: errorCode)
            switch rcode {
            case .noError, .nxDomain:
                if let chain = CellularDNS.assembleAnswerChain(query: active.parsed, records: active.records, negative: true) {
                    finish(token: token, rcode: rcode, answers: chain, recursionAvailable: true)
                } else {
                    finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                }
            case .refused:
                finish(token: token, rcode: .refused, answers: [], recursionAvailable: false)
            default:
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
            }

        case .record(let flags, let callbackInterfaceIndex, let fullname, let rrtype, let rrclass, let rdata, let ttl):
            // Callback interfaceIndex 0 is legitimate on iOS; reject any mismatched nonzero interface.
            guard callbackInterfaceIndex == 0 || callbackInterfaceIndex == active.interfaceIndex else {
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                return
            }
            let cnameType = CellularDNSRecordType.cname.rawValue
            guard rrclass == CellularDNS.classIN,
                  rrtype == active.parsed.qtype || (active.parsed.qtype != cnameType && rrtype == cnameType) else {
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                return
            }
            guard let wireOwnerBytes = CellularDNS.parsePresentationName(fullname),
                  let parsedOwner = CellularDNS.parseWireName(wireOwnerBytes, at: 0),
                  parsedOwner.nextOffset == wireOwnerBytes.count,
                  !CellularDNS.isBlockedDomain(labels: parsedOwner.labels) else {
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                return
            }
            let canonicalOwner = CellularDNS.canonicalWireName(from: parsedOwner.labels)
            let wireOwner = Data(wireOwnerBytes)

            if (flags & CellularDNS.Flags.add) == 0 {
                if let idx = active.records.firstIndex(where: {
                    $0.canonicalOwner == canonicalOwner && $0.rrtype == rrtype && $0.rrclass == rrclass && $0.rdata == rdata
                }) {
                    active.rdataBytes -= active.records[idx].rdata.count
                    active.records.remove(at: idx)
                }
                return
            }

            guard CellularDNS.validateRData(rrtype: rrtype, rdata: rdata) else {
                finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                return
            }
            let clampedTTL = min(ttl, CellularDNS.maxTTL)
            if let existingIndex = active.records.firstIndex(where: {
                $0.canonicalOwner == canonicalOwner && $0.rrtype == rrtype && $0.rrclass == rrclass && $0.rdata == rdata
            }) {
                let existing = active.records[existingIndex]
                if clampedTTL < existing.ttl {
                    active.records[existingIndex] = CellularDNS.ValidatedRecord(
                        canonicalOwner: existing.canonicalOwner,
                        wireOwner: existing.wireOwner,
                        rrtype: existing.rrtype,
                        rrclass: existing.rrclass,
                        ttl: clampedTTL,
                        rdata: existing.rdata
                    )
                }
            } else {
                guard active.records.count < CellularDNS.maxRecordsPerQuery,
                      active.rdataBytes + rdata.count <= CellularDNS.maxAccumulatedRDataBytes else {
                    finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                    return
                }
                active.rdataBytes += rdata.count
                active.records.append(CellularDNS.ValidatedRecord(
                    canonicalOwner: canonicalOwner,
                    wireOwner: wireOwner,
                    rrtype: rrtype,
                    rrclass: rrclass,
                    ttl: clampedTTL,
                    rdata: rdata
                ))
            }

            if (flags & CellularDNS.Flags.moreComing) == 0 {
                let readyToFinalize = active.parsed.qtype == cnameType
                    || active.records.contains(where: { $0.rrtype == active.parsed.qtype })
                guard readyToFinalize else { return }
                if let chain = CellularDNS.assembleAnswerChain(query: active.parsed, records: active.records, negative: false) {
                    finish(token: token, rcode: .noError, answers: chain, recursionAvailable: true)
                } else {
                    finish(token: token, rcode: .serverFailure, answers: [], recursionAvailable: false)
                }
            }
        }
    }

    // MARK: - Public Apple dnssd adapter

    static var systemStarter: CellularDNSQueryStarter {
        #if canImport(dnssd)
        return { interfaceIndex, fullname, rrtype, rrclass, queue, handler in
            guard CellularDNS.isValidInterfaceIndex(interfaceIndex) else {
                return .failure(CellularDNS.ErrorCode.badInterfaceIndex)
            }
            let box = CallbackBox(onEvent: handler)
            let contextBox = Unmanaged.passRetained(box)
            var serviceRef: DNSServiceRef?
            let startError = fullname.withCString { cName in
                DNSServiceQueryRecord(
                    &serviceRef,
                    DNSServiceFlags(kDNSServiceFlagsReturnIntermediates),
                    interfaceIndex,
                    cName,
                    rrtype,
                    rrclass,
                    SystemDNSServiceHandle.callback,
                    contextBox.toOpaque()
                )
            }
            guard startError == DNSServiceErrorType(kDNSServiceErr_NoError), let createdRef = serviceRef else {
                box.active = false
                box.onEvent = nil
                if let createdRef = serviceRef {
                    DNSServiceRefDeallocate(createdRef)
                }
                contextBox.release()
                return .failure(startError == DNSServiceErrorType(kDNSServiceErr_NoError)
                    ? CellularDNS.ErrorCode.unknown
                    : startError)
            }
            let queueError = DNSServiceSetDispatchQueue(createdRef, queue)
            guard queueError == DNSServiceErrorType(kDNSServiceErr_NoError) else {
                box.active = false
                box.onEvent = nil
                DNSServiceRefDeallocate(createdRef)
                contextBox.release()
                return .failure(queueError)
            }
            return .success(SystemDNSServiceHandle(ref: createdRef, box: box, contextBox: contextBox, queue: queue))
        }
        #else
        return { _, _, _, _, _, _ in .failure(CellularDNS.ErrorCode.serviceNotRunning) }
        #endif
    }
}

#if canImport(dnssd)
private final class CallbackBox {
    var active = true
    var onEvent: ((CellularDNSRawEvent) -> Void)?

    init(onEvent: @escaping (CellularDNSRawEvent) -> Void) {
        self.onEvent = onEvent
    }
}

/// Owns a `DNSServiceRef` and its retained callback box; deallocates solely on `queue`.
private final class SystemDNSServiceHandle: CellularDNSQueryHandle {
    private var ref: DNSServiceRef?
    private let box: CallbackBox
    private var contextBox: Unmanaged<CallbackBox>?
    private let queue: DispatchQueue
    private var cancelled = false

    static let callback: DNSServiceQueryRecordReply = { _, flags, interfaceIndex, errorCode, fullname, rrtype, rrclass, rdlen, rdata, ttl, context in
        guard let context else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
        guard box.active, let onEvent = box.onEvent else { return }
        if errorCode != DNSServiceErrorType(kDNSServiceErr_NoError) {
            onEvent(.error(errorCode, interfaceIndex: interfaceIndex))
            return
        }
        guard let fullname else {
            onEvent(.error(CellularDNS.ErrorCode.invalid, interfaceIndex: interfaceIndex))
            return
        }
        let payload: Data
        if rdlen == 0 {
            payload = Data()
        } else {
            guard let rdata else {
                onEvent(.error(CellularDNS.ErrorCode.invalid, interfaceIndex: interfaceIndex))
                return
            }
            payload = Data(bytes: rdata, count: Int(rdlen))
        }
        var mappedFlags: UInt32 = 0
        if (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0 {
            mappedFlags |= CellularDNS.Flags.moreComing
        }
        if (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0 {
            mappedFlags |= CellularDNS.Flags.add
        }
        onEvent(.record(
            flags: mappedFlags,
            interfaceIndex: interfaceIndex,
            fullname: String(cString: fullname),
            rrtype: rrtype,
            rrclass: rrclass,
            rdata: payload,
            ttl: ttl
        ))
    }

    init(ref: DNSServiceRef, box: CallbackBox, contextBox: Unmanaged<CallbackBox>, queue: DispatchQueue) {
        self.ref = ref
        self.box = box
        self.contextBox = contextBox
        self.queue = queue
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        box.active = false
        box.onEvent = nil
        if let ref {
            self.ref = nil
            DNSServiceRefDeallocate(ref)
        }
        if let contextBox {
            self.contextBox = nil
            contextBox.release()
        }
    }

    deinit {
        guard ref != nil || contextBox != nil else { return }
        let ref = self.ref
        let contextBox = self.contextBox
        let box = self.box
        self.ref = nil
        self.contextBox = nil
        queue.async {
            box.active = false
            box.onEvent = nil
            if let ref { DNSServiceRefDeallocate(ref) }
            contextBox?.release()
        }
    }
}
#endif
