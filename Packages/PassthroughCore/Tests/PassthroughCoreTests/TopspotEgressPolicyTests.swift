import Foundation
import Network
import XCTest
@testable import PassthroughCore

/// Inspects the real parameter factory and DNS responses in-process; no socket
/// is opened. Actual DNS routing and cellular loss still need the W1 device run.
final class TopspotEgressPolicyTests: XCTestCase {
    func testStrictCellularAppliesToBothTransportsWithoutConsultingDiagnosticPin() {
        var config = SOCKS5Server.Configuration()
        config.strictCellular = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return nil
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
            XCTAssertTrue(parameters.preferNoProxies)
        }
    }

    func testInheritedDefaultsStillConsultDiagnosticPinForBothTransports() {
        let server = SOCKS5Server(configuration: .init(), authenticator: nil)
        var calls = 0
        for tcp in [true, false] {
            _ = server.remoteParameters(tcp: tcp) {
                calls += 1
                return nil
            }
        }
        XCTAssertEqual(calls, 2)
    }

    func testMissingDeviceResolverIsSeparateFromInheritedFallback() {
        XCTAssertNil(DNSRedirect.deviceServer(from: []))
        XCTAssertNil(DNSRedirect.deviceServer(from: ["::1", "0.0.0.0"]))
        XCTAssertEqual(DNSRedirect.server(from: []), DNSRedirect.fallback)
        let fixture = "192.0.2.53"
        XCTAssertEqual(DNSRedirect.deviceServer(from: ["127.0.0.1", fixture]), fixture)
    }

    func testRefusalKeepsTransactionAndQuestionButNotAdditionalRecords() {
        // "w1.invalid", type A / class IN; empty EDNS0 record.
        let question: [UInt8] = [2, 119, 49, 7] + Array("invalid".utf8) + [0, 0, 1, 0, 1]
        let additional: [UInt8] = [0, 0, 41, 4, 208, 0, 0, 0, 0, 0, 0]
        for rd: UInt8 in [0, 1] {
            let query: [UInt8] = [0x12, 0x34, rd, 0, 0, 1, 0, 0, 0, 0, 0, 1]
            let response: [UInt8] = [0x12, 0x34, 0x80 | rd, 0x05, 0, 1, 0, 0, 0, 0, 0, 0]
            XCTAssertEqual(DNSRedirect.refusal(for: Data(query + question + additional)),
                           Data(response + question))
        }
    }

    func testStrictCellularMonitorStateClearsOnLossAbsentStopAndIgnoresStaleCallbacks() {
        var state = StrictCellularMonitorState<String>()
        XCTAssertEqual(state.generation, 0)
        XCTAssertNil(state.interface)

        let gen1 = state.begin()
        XCTAssertEqual(gen1, 1)
        XCTAssertNil(state.interface)

        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertEqual(state.interface, "pdp_ip0")

        // A new concrete cellular interface replaces the prior one.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip1"))
        XCTAssertEqual(state.interface, "pdp_ip1")

        // Satisfied path without a cellular interface clears the prior pin.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: nil))
        XCTAssertNil(state.interface)

        // Path loss clears the interface even if one was reported.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertTrue(state.update(generation: gen1, satisfied: false, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)

        // Stop clears the interface and rejects stale callbacks from the stopped monitor.
        XCTAssertTrue(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        state.clear()
        XCTAssertNil(state.interface)
        XCTAssertGreaterThan(state.generation, gen1)
        XCTAssertFalse(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)

        // Restart advances the generation; stale callbacks cannot overwrite or clear it.
        let gen2 = state.begin()
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertFalse(state.update(generation: gen1, satisfied: true, cellularInterface: "pdp_ip0"))
        XCTAssertNil(state.interface)
        XCTAssertTrue(state.update(generation: gen2, satisfied: true, cellularInterface: "pdp_ip2"))
        XCTAssertFalse(state.update(generation: gen1, satisfied: false, cellularInterface: nil))
        XCTAssertEqual(state.interface, "pdp_ip2")
    }

    func testStrictCellularConstraintSetsInterfaceOrTypeNeverBoth() throws {
        for tcp in [true, false] {
            let fallback = tcp ? NWParameters.tcp : NWParameters.udp
            SOCKS5Server.applyCellularConstraint(interface: nil, to: fallback)
            XCTAssertEqual(fallback.requiredInterfaceType, .cellular)
            XCTAssertNil(fallback.requiredInterface)
        }

        // Uses loopback only to inspect NWParameters' mutually exclusive properties
        // on Macs without cellular; non-cellular filtering is tested separately below.
        guard let interface = Self.availableLoopbackInterface() else {
            throw XCTSkip("No loopback interface available to verify NWParameters constraint")
        }
        for tcp in [true, false] {
            let pinned = tcp ? NWParameters.tcp : NWParameters.udp
            SOCKS5Server.applyCellularConstraint(interface: interface, to: pinned)
            XCTAssertEqual(pinned.requiredInterface, interface)
            XCTAssertEqual(pinned.requiredInterfaceType, .other)
        }
    }

    func testStrictCellularRejectsNonCellularInterfaceAndStopInvalidatesGeneration() throws {
        guard let interface = Self.availableLoopbackInterface() else {
            throw XCTSkip("No loopback interface available")
        }
        var config = SOCKS5Server.Configuration()
        config.listens = false
        config.strictCellular = true
        config.cellularOnly = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)

        XCTAssertTrue(server.recordCellularPath(
            satisfied: true,
            supportsIPv6: true,
            availableInterfaces: [interface],
            generation: server.currentCellularMonitorGeneration
        ))
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return interface
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
            XCTAssertTrue(parameters.preferNoProxies)
        }

        try server.start()
        let activeGeneration = server.currentCellularMonitorGeneration
        XCTAssertGreaterThan(activeGeneration, 0)
        server.stop()
        XCTAssertGreaterThan(server.currentCellularMonitorGeneration, activeGeneration)
        XCTAssertFalse(server.recordCellularPath(
            satisfied: true,
            supportsIPv6: true,
            availableInterfaces: [interface],
            generation: activeGeneration
        ))
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                XCTFail("Strict cellular cannot select a diagnostic interface")
                return interface
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
        }
    }

    func testUpstreamCellularOnlyKeepsRequiredInterfaceTypeSemantics() {
        var config = SOCKS5Server.Configuration()
        config.cellularOnly = true
        let server = SOCKS5Server(configuration: config, authenticator: nil)
        var calls = 0
        for tcp in [true, false] {
            let parameters = server.remoteParameters(tcp: tcp) {
                calls += 1
                return nil
            }
            XCTAssertEqual(parameters.requiredInterfaceType, .cellular)
            XCTAssertNil(parameters.requiredInterface)
        }
        XCTAssertEqual(calls, 2)
    }

    private static func availableLoopbackInterface() -> NWInterface? {
        let found = Locked<NWInterface?>(nil)
        let signaled = Locked(false)
        let sem = DispatchSemaphore(value: 0)
        let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied,
                  let iface = path.availableInterfaces.first(where: { $0.type == .loopback }),
                  !signaled.exchange(true) else { return }
            found.set(iface)
            sem.signal()
        }
        monitor.start(queue: DispatchQueue(label: "topspot.egress.test.loopback"))
        _ = sem.wait(timeout: .now() + 2)
        monitor.cancel()
        return found.get()
    }

    // MARK: - R1.1 Cellular-scoped system DNS (offline seams, no sockets or network)

    private final class FakeDNSHandle: CellularDNSQueryHandle {
        let onCancel: () -> Void
        private(set) var cancelCount = 0

        init(onCancel: @escaping () -> Void = {}) {
            self.onCancel = onCancel
        }

        func cancel() {
            cancelCount += 1
            onCancel()
        }
    }

    private struct FakeDNSStart {
        let interfaceIndex: UInt32
        let fullname: String
        let rrtype: UInt16
        let rrclass: UInt16
        let queue: DispatchQueue
        let handler: (CellularDNSRawEvent) -> Void
        let handle: FakeDNSHandle
    }

    private enum DNSFixture {
        static func wireName(_ labels: [String]) -> [UInt8] {
            var out: [UInt8] = []
            for label in labels {
                let bytes = Array(label.utf8)
                out.append(UInt8(bytes.count))
                out.append(contentsOf: bytes)
            }
            out.append(0)
            return out
        }

        static func ednsOPT(udpSize: UInt16 = 1232, version: UInt8 = 0, extRCODE: UInt8 = 0, flags: UInt16 = 0, rdata: [UInt8] = []) -> [UInt8] {
            [0, 0, 41, UInt8(udpSize >> 8), UInt8(udpSize & 0xFF), extRCODE, version, UInt8(flags >> 8), UInt8(flags & 0xFF), UInt8(rdata.count >> 8), UInt8(rdata.count & 0xFF)] + rdata
        }

        static func query(id: UInt16 = 0x1A2B, rd: Bool = true, labels: [String], qtype: UInt16, qclass: UInt16 = 1, additional: [UInt8] = [], arcount: UInt16? = nil) -> Data {
            let ar = arcount ?? (additional.isEmpty ? 0 : 1)
            let b2: UInt8 = rd ? 0x01 : 0x00
            var out: [UInt8] = [
                UInt8(id >> 8), UInt8(id & 0xFF), b2, 0,
                0, 1, 0, 0, 0, 0, UInt8(ar >> 8), UInt8(ar & 0xFF)
            ]
            out.append(contentsOf: wireName(labels))
            out.append(contentsOf: [UInt8(qtype >> 8), UInt8(qtype & 0xFF), UInt8(qclass >> 8), UInt8(qclass & 0xFF)])
            out.append(contentsOf: additional)
            return Data(out)
        }

        static func soaRData(mname: [String], rname: [String], serial: UInt32 = 1) -> Data {
            var out = wireName(mname) + wireName(rname)
            out.append(contentsOf: [UInt8((serial >> 24) & 0xFF), UInt8((serial >> 16) & 0xFF), UInt8((serial >> 8) & 0xFF), UInt8(serial & 0xFF)])
            out.append(contentsOf: [0, 0, 7, 8, 0, 0, 3, 132, 0, 9, 58, 128, 0, 1, 81, 128])
            return Data(out)
        }

        static func header(of message: Data) -> (id: UInt16, flags1: UInt8, flags2: UInt8, qd: UInt16, an: UInt16, ns: UInt16, ar: UInt16) {
            let b = [UInt8](message)
            func word(_ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
            return (word(0), b[2], b[3], word(4), word(6), word(8), word(10))
        }

        static func resolveSync(_ resolver: CellularDNSResolver, query: Data, transport: CellularDNSTransport = .udp, interfaceIndex: UInt32 = 14, timeout: TimeInterval = 2) -> CellularDNSOutcome {
            let sem = DispatchSemaphore(value: 0)
            let result = Locked<CellularDNSOutcome>(.cancelled)
            let q = DispatchQueue(label: "topspot.egress.test.completion")
            _ = resolver.resolve(query: query, transport: transport, interfaceIndex: interfaceIndex, completionQueue: q) { outcome in
                result.set(outcome)
                sem.signal()
            }
            XCTAssertEqual(sem.wait(timeout: .now() + timeout), .success)
            return result.get()
        }

        static func ipv4Address(_ bytes: [UInt8], port: UInt16) -> SOCKS5.Address {
            SOCKS5.Address(raw: SOCKS5.Address.ipv4(bytes, port: port))!
        }
    }

    func testCellularDNSInterfaceIndexValidation() {
        XCTAssertNil(CellularDNS.validatedInterfaceIndex(0))
        XCTAssertNil(CellularDNS.validatedInterfaceIndex(-1))
        XCTAssertNil(CellularDNS.validatedInterfaceIndex(Int(UInt32.max)))
        XCTAssertEqual(CellularDNS.validatedInterfaceIndex(1), 1)
        XCTAssertEqual(CellularDNS.validatedInterfaceIndex(14), 14)

        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(0))
        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(UInt32.max))
        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(UInt32.max - 1))
        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(UInt32.max - 2))
        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(UInt32.max - 3))
        XCTAssertFalse(CellularDNS.isValidInterfaceIndex(UInt32(Int32.max) + 1))
        XCTAssertTrue(CellularDNS.isValidInterfaceIndex(1))
        XCTAssertTrue(CellularDNS.isValidInterfaceIndex(14))
        XCTAssertTrue(CellularDNS.isValidInterfaceIndex(UInt32(Int32.max)))
    }

    func testLocalDNSRouteDispatchRespectsStrictDeviceResolverAndExplicitPaths() {
        let localDNS = DNSFixture.ipv4Address([192, 168, 1, 1], port: 53)
        let localHTTP = DNSFixture.ipv4Address([192, 168, 1, 1], port: 443)
        let explicitDNS = DNSFixture.ipv4Address([192, 0, 2, 53], port: 53)
        let resolver = CellularDNSResolver(starter: { _, _, _, _, _, _ in .failure(CellularDNS.ErrorCode.serviceNotRunning) })

        var strictDevice = SOCKS5Server.Configuration()
        strictDevice.listens = false
        strictDevice.strictCellular = true
        strictDevice.localDNSFallback = .deviceResolverOnly

        let missingIndex = SOCKS5Server(configuration: strictDevice, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { nil })
        XCTAssertEqual(missingIndex.localDNSRoute(for: localDNS), .refuse)
        XCTAssertEqual(missingIndex.localDNSRoute(for: explicitDNS), .direct)
        XCTAssertEqual(missingIndex.localDNSRoute(for: localHTTP), .direct)

        let zeroIndex = SOCKS5Server(configuration: strictDevice, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { 0 })
        XCTAssertEqual(zeroIndex.localDNSRoute(for: localDNS), .refuse)

        let sentinelIndex = SOCKS5Server(configuration: strictDevice, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { UInt32.max })
        XCTAssertEqual(sentinelIndex.localDNSRoute(for: localDNS), .refuse)

        let validIndex = SOCKS5Server(configuration: strictDevice, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { 14 })
        XCTAssertEqual(validIndex.localDNSRoute(for: localDNS), .cellularSystemDNS(interfaceIndex: 14))
        XCTAssertEqual(validIndex.localDNSRoute(for: explicitDNS), .direct)
        XCTAssertEqual(validIndex.localDNSRoute(for: localHTTP), .direct)

        var noRefuseLocal = strictDevice
        noRefuseLocal.refuseLocalDestinations = false
        let allowLocal = SOCKS5Server(configuration: noRefuseLocal, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { 14 })
        XCTAssertEqual(allowLocal.localDNSRoute(for: localDNS), .direct)

        var strictInherited = strictDevice
        strictInherited.localDNSFallback = .inherited
        let inheritedServer = SOCKS5Server(configuration: strictInherited, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { 14 })
        XCTAssertEqual(inheritedServer.localDNSRoute(for: localDNS), .inheritedRedirect)

        var nonStrictDevice = strictDevice
        nonStrictDevice.strictCellular = false
        let nonStrictServer = SOCKS5Server(configuration: nonStrictDevice, authenticator: nil, cellularDNS: resolver, cellularInterfaceIndexProvider: { 14 })
        XCTAssertEqual(nonStrictServer.localDNSRoute(for: localDNS), .inheritedRedirect)
    }

    func testCellularDNSQueryValidationBlocksPrivateMDNSUnsupportedAndMalformed() {
        let starts = Locked(0)
        let resolver = CellularDNSResolver(starter: { _, _, _, _, _, _ in
            starts.set(starts.get() + 1)
            return .failure(CellularDNS.ErrorCode.serviceNotRunning)
        })
        defer { resolver.close() }

        // Invalid interface index refuses without calling starter.
        let validA = DNSFixture.query(labels: ["example", "com"], qtype: CellularDNSRecordType.a.rawValue)
        if case .response(let refused) = DNSFixture.resolveSync(resolver, query: validA, interfaceIndex: 0) {
            XCTAssertEqual(DNSFixture.header(of: refused).flags2 & 0x0F, CellularDNSRCode.refused.rawValue)
        } else {
            XCTFail("Expected REFUSED for zero interface index")
        }

        // Local, mDNS, private, and reverse lookups are refused without calling starter.
        for labels in [
            ["localhost"],
            ["foo", "localhost"],
            ["local"],
            ["printer", "local"],
            ["home", "arpa"],
            ["router", "home", "arpa"],
            ["internal"],
            ["db", "internal"],
            ["host", "localdomain"],
            ["1", "1", "168", "192", "in-addr", "arpa"],
            ["1", "0", "0", "0", "ip6", "arpa"],
            ["192", "168", "1", "1"],
            ["127", "1"],
        ] {
            let q = DNSFixture.query(labels: labels, qtype: CellularDNSRecordType.a.rawValue)
            guard case .response(let resp) = DNSFixture.resolveSync(resolver, query: q) else {
                return XCTFail("Expected REFUSED for \(labels.joined(separator: "."))")
            }
            XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.refused.rawValue, labels.joined(separator: "."))
        }

        // Unsupported QTYPE and QCLASS return NOTIMP without calling starter.
        for qtype: UInt16 in [12, 251, 252, 255] {
            let q = DNSFixture.query(labels: ["example", "com"], qtype: qtype)
            guard case .response(let resp) = DNSFixture.resolveSync(resolver, query: q) else {
                return XCTFail("Expected NOTIMP for qtype \(qtype)")
            }
            XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.notImplemented.rawValue)
        }
        let chaos = DNSFixture.query(labels: ["example", "com"], qtype: 1, qclass: 3)
        if case .response(let resp) = DNSFixture.resolveSync(resolver, query: chaos) {
            XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.notImplemented.rawValue)
        } else {
            XCTFail("Expected NOTIMP for non-IN class")
        }

        // Bad EDNS returns FORMERR without calling starter.
        let badEDNSQueries: [Data] = [
            DNSFixture.query(labels: ["example", "com"], qtype: 1, additional: DNSFixture.ednsOPT(version: 1)),
            DNSFixture.query(labels: ["example", "com"], qtype: 1, additional: DNSFixture.ednsOPT(extRCODE: 1)),
            DNSFixture.query(labels: ["example", "com"], qtype: 1, additional: DNSFixture.ednsOPT(rdata: [0, 10, 0, 8, 1, 2])),
            DNSFixture.query(labels: ["example", "com"], qtype: 1, additional: [1, 97, 0, 0, 41, 4, 208, 0, 0, 0, 0, 0, 0]),
            DNSFixture.query(labels: ["example", "com"], qtype: 1, additional: DNSFixture.ednsOPT() + [0xFF]),
            DNSFixture.query(labels: ["example", "com"], qtype: 1, arcount: 2),
        ]
        for q in badEDNSQueries {
            guard case .response(let resp) = DNSFixture.resolveSync(resolver, query: q) else {
                return XCTFail("Expected FORMERR for bad EDNS")
            }
            XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.formError.rawValue)
        }

        // Non-queries, compressed question names, and trailing garbage drop silently.
        var responseHeader = validA
        responseHeader[2] |= 0x80
        let compressedQuestion = Data([0x00, 0x01, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 0x0C, 0, 1, 0, 1])
        let trailingGarbage = validA + Data([0x00])
        var tcQuery = validA; tcQuery[2] |= 0x02
        var zQuery = validA; zQuery[3] |= 0x40
        var rcodeQuery = validA; rcodeQuery[3] |= 0x05
        var opcodeQuery = validA; opcodeQuery[2] |= 0x08
        for bad in [Data("not-dns".utf8), responseHeader, compressedQuestion, trailingGarbage, tcQuery, zQuery, rcodeQuery, opcodeQuery] {
            XCTAssertEqual(DNSFixture.resolveSync(resolver, query: bad), .drop)
            XCTAssertNil(DNSRedirect.refusal(for: bad))
        }

        XCTAssertEqual(starts.get(), 0, "Invalid/private queries must never invoke DNSServiceQueryRecord")
    }

    func testCellularDNSResolvesA_AAAA_RootSOAWithCallbackInterfaceZeroAndPreservesExactQuestion() {
        let starts = Locked<[FakeDNSStart]>([])
        let resolver = CellularDNSResolver(starter: { index, fullname, rrtype, rrclass, queue, handler in
            let handle = FakeDNSHandle()
            starts.set(starts.get() + [FakeDNSStart(interfaceIndex: index, fullname: fullname, rrtype: rrtype, rrclass: rrclass, queue: queue, handler: handler, handle: handle)])
            queue.async {
                switch rrtype {
                case CellularDNSRecordType.a.rawValue:
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 10]), ttl: 120))
                case CellularDNSRecordType.aaaa.rawValue:
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 14, fullname: "example.com.", rrtype: 28, rrclass: 1, rdata: Data([0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]), ttl: 60))
                case CellularDNSRecordType.soa.rawValue:
                    let soa = DNSFixture.soaRData(mname: ["a", "root-servers", "net"], rname: ["nstld", "verisign-grs", "com"])
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: ".", rrtype: 6, rrclass: 1, rdata: soa, ttl: 86400))
                default:
                    handler(.error(CellularDNS.ErrorCode.noSuchRecord, interfaceIndex: 0))
                }
            }
            return .success(handle)
        })
        defer { resolver.close() }

        // Mixed-case A query with EDNS0; callback interfaceIndex 0 is legitimate.
        let qA = DNSFixture.query(id: 0x4242, labels: ["ExAmPlE", "CoM"], qtype: 1, additional: DNSFixture.ednsOPT(udpSize: 1400))
        guard case .response(let rA) = DNSFixture.resolveSync(resolver, query: qA, interfaceIndex: 14) else {
            return XCTFail("Expected A response")
        }
        let hA = DNSFixture.header(of: rA)
        XCTAssertEqual(hA.id, 0x4242)
        XCTAssertEqual(hA.flags1 & 0x83, 0x81) // QR=1, TC=0, RD=1
        XCTAssertEqual(hA.flags2 & 0x8F, 0x80) // RA=1, NOERROR
        XCTAssertEqual(hA.qd, 1)
        XCTAssertEqual(hA.an, 1)
        XCTAssertEqual(hA.ar, 1)
        let exactQuestionA = Data(DNSFixture.wireName(["ExAmPlE", "CoM"]) + [0, 1, 0, 1])
        XCTAssertEqual(rA.subdata(in: 12 ..< (12 + exactQuestionA.count)), exactQuestionA)

        // AAAA query with matching cellular interfaceIndex 14.
        let qAAAA = DNSFixture.query(id: 0x1111, labels: ["example", "com"], qtype: 28)
        guard case .response(let rAAAA) = DNSFixture.resolveSync(resolver, query: qAAAA, interfaceIndex: 14) else {
            return XCTFail("Expected AAAA response")
        }
        XCTAssertEqual(DNSFixture.header(of: rAAAA).an, 1)
        XCTAssertEqual(DNSFixture.header(of: rAAAA).ar, 0)

        // Root SOA query with callback interfaceIndex 0.
        let qSOA = DNSFixture.query(id: 0x7777, labels: [], qtype: 6)
        guard case .response(let rSOA) = DNSFixture.resolveSync(resolver, query: qSOA, interfaceIndex: 14) else {
            return XCTFail("Expected root SOA response")
        }
        let hSOA = DNSFixture.header(of: rSOA)
        XCTAssertEqual(hSOA.id, 0x7777)
        XCTAssertEqual(hSOA.an, 1)
        XCTAssertEqual(hSOA.flags2 & 0x0F, CellularDNSRCode.noError.rawValue)
        XCTAssertEqual(rSOA.subdata(in: 12 ..< 17), Data([0, 0, 6, 0, 1]))

        XCTAssertEqual(starts.get().map(\.interfaceIndex), [14, 14, 14])
        XCTAssertEqual(starts.get().map(\.fullname), ["ExAmPlE.CoM.", "example.com.", "."])
    }

    func testCellularDNSCNAMEChain_Intermediates_Remove_AndNegativeHandling() {
        let script = Locked<@Sendable (DispatchQueue, @escaping (CellularDNSRawEvent) -> Void) -> Void>({ _, _ in })
        let resolver = CellularDNSResolver(starter: { _, _, _, _, queue, handler in
            let handle = FakeDNSHandle()
            script.get()(queue, handler)
            return .success(handle)
        })
        defer { resolver.close() }

        // Intermediate CNAME arrives with MoreComing=false before final A record.
        script.set { queue, handler in
            let cname = Data(DNSFixture.wireName(["cdn", "example", "net"]))
            queue.async {
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 5, rrclass: 1, rdata: cname, ttl: 300))
            }
            queue.asyncAfter(deadline: .now() + 0.02) {
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "cdn.example.net.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "cdn.example.net.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 30))
            }
        }
        let q = DNSFixture.query(labels: ["www", "example", "com"], qtype: 1)
        guard case .response(let resp) = DNSFixture.resolveSync(resolver, query: q) else {
            return XCTFail("Expected chained CNAME+A response")
        }
        XCTAssertEqual(DNSFixture.header(of: resp).an, 2)
        XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.noError.rawValue)

        // CNAME followed by NoSuchRecord yields NOERROR with the CNAME record.
        script.set { queue, handler in
            let cname = Data(DNSFixture.wireName(["cdn", "example", "net"]))
            queue.async {
                handler(.record(flags: CellularDNS.Flags.add | CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 5, rrclass: 1, rdata: cname, ttl: 120))
                handler(.error(CellularDNS.ErrorCode.noSuchRecord, interfaceIndex: 0))
            }
        }
        guard case .response(let nodata) = DNSFixture.resolveSync(resolver, query: q) else {
            return XCTFail("Expected NODATA after CNAME")
        }
        XCTAssertEqual(DNSFixture.header(of: nodata).flags2 & 0x0F, CellularDNSRCode.noError.rawValue)
        XCTAssertEqual(DNSFixture.header(of: nodata).an, 1)

        // NoSuchName yields NXDOMAIN; Refused/PolicyDenied yield REFUSED; Unknown yields SERVFAIL.
        let cases: [(Int32, UInt32, CellularDNSRCode)] = [
            (CellularDNS.ErrorCode.noSuchRecord, 0, .noError),
            (CellularDNS.ErrorCode.noSuchName, 0, .nxDomain),
            (CellularDNS.ErrorCode.refused, 0, .refused),
            (CellularDNS.ErrorCode.policyDenied, 0, .refused),
            (CellularDNS.ErrorCode.serviceNotRunning, 0, .serverFailure),
            (CellularDNS.ErrorCode.noSuchRecord, 9, .serverFailure), // wrong nonzero interfaceIndex
        ]
        for (code, cbIf, expected) in cases {
            script.set { queue, handler in
                queue.async { handler(.error(code, interfaceIndex: cbIf)) }
            }
            guard case .response(let errResp) = DNSFixture.resolveSync(resolver, query: q) else {
                return XCTFail("Expected error response for \(code)")
            }
            XCTAssertEqual(DNSFixture.header(of: errResp).flags2 & 0x0F, expected.rawValue, "code=\(code) cbIf=\(cbIf)")
            XCTAssertEqual(DNSFixture.header(of: errResp).an, 0)
        }

        // Remove flag prevents a record from being emitted.
        script.set { queue, handler in
            queue.async {
                handler(.record(flags: CellularDNS.Flags.add | CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                handler(.record(flags: CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 2]), ttl: 60))
            }
        }
        guard case .response(let afterRemove) = DNSFixture.resolveSync(resolver, query: q) else {
            return XCTFail("Expected response after remove")
        }
        XCTAssertEqual(DNSFixture.header(of: afterRemove).an, 1)

        // CNAME cycle, CNAME+A conflict, and stray unrelated owner fail closed with SERVFAIL.
        let unsafeScripts: [@Sendable (DispatchQueue, @escaping (CellularDNSRawEvent) -> Void) -> Void] = [
            { queue, handler in
                let b = Data(DNSFixture.wireName(["b", "example", "com"]))
                let w = Data(DNSFixture.wireName(["www", "example", "com"]))
                queue.async {
                    handler(.record(flags: CellularDNS.Flags.add | CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 5, rrclass: 1, rdata: b, ttl: 60))
                    handler(.record(flags: CellularDNS.Flags.add | CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "b.example.com.", rrtype: 5, rrclass: 1, rdata: w, ttl: 60))
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "b.example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                }
            },
            { queue, handler in
                let b = Data(DNSFixture.wireName(["b", "example", "com"]))
                queue.async {
                    handler(.record(flags: CellularDNS.Flags.add | CellularDNS.Flags.moreComing, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 5, rrclass: 1, rdata: b, ttl: 60))
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "www.example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                }
            },
            { queue, handler in
                queue.async {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "other.example.org.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                }
            },
        ]
        for unsafe in unsafeScripts {
            script.set(unsafe)
            guard case .response(let fail) = DNSFixture.resolveSync(resolver, query: q) else {
                return XCTFail("Expected SERVFAIL for unsafe chain")
            }
            XCTAssertEqual(DNSFixture.header(of: fail).flags2 & 0x0F, CellularDNSRCode.serverFailure.rawValue)
            XCTAssertEqual(DNSFixture.header(of: fail).an, 0)
        }
    }

    func testCellularDNSValidatesRDataAndFailsClosedOnUnsafeOrMalformedRecords() {
        // Valid records.
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 1, rdata: Data([192, 0, 2, 1])))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 28, rdata: Data([0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 28, rdata: Data([0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 192, 0, 2, 1])))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 5, rdata: Data(DNSFixture.wireName(["target", "example", "com"]))))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 6, rdata: DNSFixture.soaRData(mname: ["ns1", "example", "com"], rname: ["hostmaster", "example", "com"])))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 16, rdata: Data([0]))) // empty character-string
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 16, rdata: Data([2, 0x68, 0x69, 3, 0x62, 0x79, 0x65])))
        // HTTPS AliasMode (0 .) and ServiceMode (1 . alpn=h2 ipv4hint=192.0.2.1 ipv6hint=2001:db8::1)
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 0, 0])))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 0] + DNSFixture.wireName(["svc", "example", "com"]))))
        let serviceMode = Data([
            0, 1, 0,
            0, 1, 0, 3, 2, 0x68, 0x32,
            0, 4, 0, 4, 192, 0, 2, 1,
            0, 6, 0, 16, 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
        ])
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 65, rdata: serviceMode))
        XCTAssertTrue(CellularDNS.validateRData(rrtype: 64, rdata: serviceMode))

        // Invalid / unsafe records.
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 1, rdata: Data([127, 0, 0, 1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 1, rdata: Data([192, 168, 1, 1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 1, rdata: Data([0, 0, 0, 0])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 1, rdata: Data([192, 0, 2])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 28, rdata: Data(repeating: 0, count: 16)))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 28, rdata: Data([0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 28, rdata: Data([0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 5, rdata: Data([0]))) // root CNAME target
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 5, rdata: Data([0xC0, 0x0C]))) // compression pointer
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 5, rdata: Data(DNSFixture.wireName(["printer", "local"]))))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 6, rdata: Data([0xC0, 0x0C, 0] + [UInt8](repeating: 0, count: 20))))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 6, rdata: DNSFixture.soaRData(mname: ["a"], rname: ["b"]) + Data([1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 16, rdata: Data()))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 16, rdata: Data([4, 0x68, 0x69])))
        // HTTPS/SVCB: out-of-order keys, compression pointer, local ipv4hint, local alias, bad no-default-alpn, bad port.
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0xC0, 0x0C])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 0] + DNSFixture.wireName(["router", "local"]))))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 3, 0, 2, 1, 187, 0, 2, 0, 0])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 4, 0, 4, 127, 0, 0, 1])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 2, 0, 1, 0])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 3, 0, 1, 80])))
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 1, 0, 1, 0]))) // empty alpn string
        XCTAssertFalse(CellularDNS.validateRData(rrtype: 65, rdata: Data([0, 1, 0, 0, 0, 0, 2, 0, 0]))) // mandatory referencing 0

        // Wrong callback interfaceIndex fails closed with SERVFAIL.
        let resolver = CellularDNSResolver(starter: { _, _, _, _, queue, handler in
            queue.async {
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 7, fullname: "example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
            }
            return .success(FakeDNSHandle())
        })
        defer { resolver.close() }
        let q = DNSFixture.query(labels: ["example", "com"], qtype: 1)
        if case .response(let resp) = DNSFixture.resolveSync(resolver, query: q, interfaceIndex: 14) {
            XCTAssertEqual(DNSFixture.header(of: resp).flags2 & 0x0F, CellularDNSRCode.serverFailure.rawValue)
            XCTAssertEqual(DNSFixture.header(of: resp).an, 0)
        } else {
            XCTFail("Expected SERVFAIL for mismatched nonzero callback interfaceIndex")
        }
    }

    func testCellularDNSSVCBAndHTTPSRejectBlockedNonRootTargetsForAliasAndServiceModes() {
        let rrtypes: [UInt16] = [
            CellularDNSRecordType.svcb.rawValue,
            CellularDNSRecordType.https.rawValue,
        ]
        let priorities: [UInt16] = [0, 1]
        let safeParams: [UInt8] = [
            0, 1, 0, 3, 2, 0x68, 0x32,
            0, 4, 0, 4, 192, 0, 2, 1,
        ]
        let unsafeTargets: [[String]] = [
            ["router", "local"],
            ["localhost"],
            ["Router", "HOME", "arpa"],
            ["db", "internal"],
            ["1", "1", "168", "192", "in-addr", "arpa"],
        ]

        func rdata(priority: UInt16, labels: [String], params: [UInt8] = []) -> Data {
            Data([UInt8(priority >> 8), UInt8(priority & 0xFF)] + DNSFixture.wireName(labels) + params)
        }

        for rrtype in rrtypes {
            for priority in priorities {
                let paramVariants: [[UInt8]] = priority == 0 ? [[]] : [[], safeParams]

                for params in paramVariants {
                    // Valid root target (AliasMode `.` and ServiceMode `.`) remains allowed.
                    XCTAssertTrue(
                        CellularDNS.validateRData(rrtype: rrtype, rdata: rdata(priority: priority, labels: [], params: params)),
                        "rrtype=\(rrtype) priority=\(priority) root should be allowed"
                    )

                    // Safe non-root target remains allowed.
                    XCTAssertTrue(
                        CellularDNS.validateRData(rrtype: rrtype, rdata: rdata(priority: priority, labels: ["svc", "example", "com"], params: params)),
                        "rrtype=\(rrtype) priority=\(priority) safe target should be allowed"
                    )

                    // Blocked non-root targets must be rejected for both priority 0 and priority 1.
                    for labels in unsafeTargets {
                        XCTAssertFalse(
                            CellularDNS.validateRData(rrtype: rrtype, rdata: rdata(priority: priority, labels: labels, params: params)),
                            "rrtype=\(rrtype) priority=\(priority) target=\(labels.joined(separator: ".")) should be rejected"
                        )
                    }
                }
            }
        }
    }

    func testCellularDNSTimeoutCapacityStaleCallbacksAndClose() {
        let handles = Locked<[FakeDNSHandle]>([])
        let savedHandler = Locked<((CellularDNSRawEvent) -> Void)?>(nil)
        let savedQueue = Locked<DispatchQueue?>(nil)
        let resolver = CellularDNSResolver(timeout: 0.08, maxConcurrentQueries: 1, starter: { _, _, _, _, queue, handler in
            let handle = FakeDNSHandle()
            handles.set(handles.get() + [handle])
            savedQueue.set(queue)
            savedHandler.set(handler)
            return .success(handle)
        })

        let q = DNSFixture.query(labels: ["example", "com"], qtype: 1)
        let q2 = DNSFixture.query(id: 0x0002, labels: ["example", "org"], qtype: 1)
        let out1 = Locked<CellularDNSOutcome?>(nil)
        let done1 = expectation(description: "timeout")
        _ = resolver.resolve(query: q, transport: .udp, interfaceIndex: 14, completionQueue: .global()) { outcome in
            out1.set(outcome)
            done1.fulfill()
        }

        // Wait until first query occupies the single slot.
        let deadline = Date().addingTimeInterval(2)
        while resolver.inFlightCount == 0, Date() < deadline { usleep(2_000) }
        XCTAssertEqual(resolver.inFlightCount, 1)

        // Second query fails immediately with SERVFAIL (capacity exhausted) without starting a second handle.
        if case .response(let full) = DNSFixture.resolveSync(resolver, query: q2) {
            XCTAssertEqual(DNSFixture.header(of: full).flags2 & 0x0F, CellularDNSRCode.serverFailure.rawValue)
        } else {
            XCTFail("Expected SERVFAIL at capacity")
        }
        XCTAssertEqual(handles.get().count, 1)

        // First query times out, cancels its handle, and ignores stale callbacks.
        wait(for: [done1], timeout: 2)
        guard case .response(let timedOut)? = out1.get() else { return XCTFail("Expected timeout SERVFAIL") }
        XCTAssertEqual(DNSFixture.header(of: timedOut).flags2 & 0x0F, CellularDNSRCode.serverFailure.rawValue)
        XCTAssertEqual(handles.get().first?.cancelCount, 1)
        XCTAssertEqual(resolver.inFlightCount, 0)
        if let queue = savedQueue.get(), let handler = savedHandler.get() {
            queue.sync {
                handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: "example.com.", rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
            }
        }

        // Close cancels in-flight query and returns .cancelled.
        let out3 = Locked<CellularDNSOutcome?>(nil)
        let done3 = expectation(description: "closed")
        _ = resolver.resolve(query: q, transport: .tcp, interfaceIndex: 14, completionQueue: .global()) { outcome in
            out3.set(outcome)
            done3.fulfill()
        }
        while resolver.inFlightCount == 0, Date() < deadline { usleep(2_000) }
        resolver.close()
        wait(for: [done3], timeout: 2)
        XCTAssertEqual(out3.get(), .cancelled)
        XCTAssertEqual(handles.get().count, 2)
        XCTAssertEqual(handles.get()[1].cancelCount, 1)
        XCTAssertEqual(resolver.inFlightCount, 0)
    }

    func testCellularDNSUDPTruncationAndTCPFraming() {
        let q = DNSFixture.query(id: 0x3333, labels: ["example", "com"], qtype: 16)
        guard case .valid(let parsed) = CellularDNS.parseQuery(q, transport: .udp) else {
            return XCTFail("Expected valid TXT query")
        }
        let bigTXT = Data([200] + [UInt8](repeating: 0x61, count: 200) + [200] + [UInt8](repeating: 0x62, count: 200) + [200] + [UInt8](repeating: 0x63, count: 200))
        let owner = Data(DNSFixture.wireName(["example", "com"]))
        let record = CellularDNS.ValidatedRecord(canonicalOwner: owner, wireOwner: owner, rrtype: 16, rrclass: 1, ttl: 60, rdata: bigTXT)
        let udp = CellularDNS.buildResponse(for: parsed, rcode: .noError, answers: [record], recursionAvailable: true, transport: .udp)
        let hUDP = DNSFixture.header(of: udp)
        XCTAssertEqual(hUDP.flags1 & 0x02, 0x02, "UDP > 512 without EDNS sets TC")
        XCTAssertEqual(hUDP.an, 0)

        let tcp = CellularDNS.buildResponse(for: parsed, rcode: .noError, answers: [record], recursionAvailable: true, transport: .tcp)
        XCTAssertEqual(DNSFixture.header(of: tcp).flags1 & 0x02, 0)
        XCTAssertEqual(DNSFixture.header(of: tcp).an, 1)
        let framed = CellularDNS.frameTCP(tcp)!
        XCTAssertEqual(CellularDNS.parseTCPFrameLength(framed.prefix(2)), tcp.count)
        XCTAssertNil(CellularDNS.parseTCPFrameLength(Data([0, 0])))
        XCTAssertNil(CellularDNS.parseTCPFrameLength(Data([0x10, 0x01]))) // > 4096 query limit
    }

    func testSOCKS5StrictDeviceResolverOnlyUDPAndTCPUseOnlyCellularDNS() throws {
        let idx = Locked<UInt32?>(14)
        let starts = Locked<[(UInt32, String, UInt16)]>([])
        let dns = CellularDNSResolver(timeout: 2, maxConcurrentQueries: 8, starter: { index, fullname, rrtype, _, queue, handler in
            starts.set(starts.get() + [(index, fullname, rrtype)])
            let handle = FakeDNSHandle()
            queue.async {
                if rrtype == CellularDNSRecordType.a.rawValue {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: fullname, rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 77]), ttl: 60))
                } else if rrtype == CellularDNSRecordType.soa.rawValue {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: ".", rrtype: 6, rrclass: 1, rdata: DNSFixture.soaRData(mname: ["a", "root-servers", "net"], rname: ["r", "root-servers", "net"]), ttl: 60))
                } else {
                    handler(.error(CellularDNS.ErrorCode.noSuchRecord, interfaceIndex: 0))
                }
            }
            return .success(handle)
        })
        var config = SOCKS5Server.Configuration()
        config.listens = false
        config.strictCellular = true
        config.refuseLocalDestinations = true
        config.logsDestinations = false
        config.localDNSFallback = .deviceResolverOnly
        let server = SOCKS5Server(configuration: config, authenticator: nil, cellularDNS: dns, cellularInterfaceIndexProvider: { idx.get() })
        try server.start()
        defer { server.stop() }

        let router = SOCKS5.Address.ipv4([192, 168, 1, 1], port: 53)

        // UDP redirected DNS uses cellular DNS (callback interfaceIndex 0) and REFUSED when cellular index disappears.
        do {
            let (mac, phone) = MemoryStream.pair()
            server.accept(phone)
            let client = StreamClient(mac)
            client.send([5, 1, 0])
            XCTAssertEqual(Array(client.read(2)), [5, 0])
            client.send([5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
            XCTAssertEqual(Array(client.read(10).prefix(2)), [5, 0])

            let q = DNSFixture.query(id: 0x2222, labels: ["example", "com"], qtype: 1)
            client.send(SOCKS5.frameDatagram(address: router, payload: q))
            let head = client.read(3)
            let len = Int(head[0]) << 8 | Int(head[1])
            XCTAssertEqual(client.read(router.count), router)
            let reply = client.read(len)
            XCTAssertEqual(DNSFixture.header(of: reply).id, 0x2222)
            XCTAssertEqual(DNSFixture.header(of: reply).an, 1)

            // Lose cellular interface: REFUSED without calling starter.
            idx.set(nil)
            let q2 = DNSFixture.query(id: 0x2223, labels: ["example", "com"], qtype: 1)
            client.send(SOCKS5.frameDatagram(address: router, payload: q2))
            let head2 = client.read(3)
            let len2 = Int(head2[0]) << 8 | Int(head2[1])
            XCTAssertEqual(client.read(router.count), router)
            let reply2 = client.read(len2)
            XCTAssertEqual(DNSFixture.header(of: reply2).id, 0x2223)
            XCTAssertEqual(DNSFixture.header(of: reply2).flags2 & 0x0F, CellularDNSRCode.refused.rawValue)
            mac.cancel()
        }

        // TCP CONNECT without validated cellular interface is refused with networkUnreachable.
        do {
            let (mac, phone) = MemoryStream.pair()
            server.accept(phone)
            let client = StreamClient(mac)
            client.send([5, 1, 0])
            XCTAssertEqual(Array(client.read(2)), [5, 0])
            client.send([5, 1, 0] + Array(router))
            XCTAssertEqual(Array(client.read(10).prefix(2)), [5, SOCKS5.Reply.networkUnreachable])
            mac.cancel()
        }

        // TCP CONNECT with cellular interface answers root SOA, handles mid-stream cellular loss with REFUSED, and closes on half-close EOF.
        idx.set(14)
        do {
            let (mac, phone) = MemoryStream.pair()
            server.accept(phone)
            let client = StreamClient(mac)
            client.send([5, 1, 0])
            XCTAssertEqual(Array(client.read(2)), [5, 0])
            client.send([5, 1, 0] + Array(router))
            XCTAssertEqual(Array(client.read(10).prefix(2)), [5, SOCKS5.Reply.succeeded])

            let qSOA = DNSFixture.query(id: 0x5555, labels: [], qtype: 6)
            client.send(CellularDNS.frameTCP(qSOA)!)
            let lenBytes = client.read(2)
            let respLen = Int(lenBytes[0]) << 8 | Int(lenBytes[1])
            let resp = client.read(respLen)
            XCTAssertEqual(DNSFixture.header(of: resp).id, 0x5555)
            XCTAssertEqual(DNSFixture.header(of: resp).an, 1)

            idx.set(nil)
            let qLost = DNSFixture.query(id: 0x5556, labels: ["example", "com"], qtype: 1)
            client.send(CellularDNS.frameTCP(qLost)!, isComplete: true)
            let lenBytes2 = client.read(2)
            let respLen2 = Int(lenBytes2[0]) << 8 | Int(lenBytes2[1])
            let resp2 = client.read(respLen2)
            XCTAssertEqual(DNSFixture.header(of: resp2).id, 0x5556)
            XCTAssertEqual(DNSFixture.header(of: resp2).flags2 & 0x0F, CellularDNSRCode.refused.rawValue)
            XCTAssertEqual(client.read(1), Data())
        }

        XCTAssertEqual(starts.get().count, 2)
        XCTAssertEqual(starts.get()[0].0, 14)
        XCTAssertEqual(starts.get()[0].1, "example.com.")
        XCTAssertEqual(starts.get()[1].0, 14)
        XCTAssertEqual(starts.get()[1].1, ".")
    }

    private final class BlockedWriteStream: ByteStream, @unchecked Sendable {
        private let inner: MemoryStream
        private let lock = NSLock()
        private var blockedSends: [(Data?, Bool, @Sendable (Error?) -> Void)] = []
        private var passThroughCount: Int
        private var onBlocked: (() -> Void)?
        var onTerminated: (@Sendable (Error?) -> Void)? {
            get { inner.onTerminated }
            set { inner.onTerminated = newValue }
        }

        init(inner: MemoryStream, passThroughCount: Int, onBlocked: (() -> Void)? = nil) {
            self.inner = inner
            self.passThroughCount = passThroughCount
            self.onBlocked = onBlocked
        }

        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
            inner.receive(maximumLength: maximumLength, completion: completion)
        }

        func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
            lock.lock()
            if passThroughCount > 0 {
                passThroughCount -= 1
                lock.unlock()
                inner.send(data, isComplete: isComplete, completion: completion)
                return
            }
            blockedSends.append((data, isComplete, completion))
            let callback = onBlocked
            onBlocked = nil
            lock.unlock()
            callback?()
        }

        var blockedCount: Int {
            lock.lock(); defer { lock.unlock() }
            return blockedSends.count
        }

        func releaseNext() -> Bool {
            lock.lock()
            guard !blockedSends.isEmpty else { lock.unlock(); return false }
            let (data, isComplete, completion) = blockedSends.removeFirst()
            lock.unlock()
            inner.send(data, isComplete: isComplete, completion: completion)
            return true
        }

        func releaseAllAndUnblock() {
            lock.lock()
            let pending = blockedSends
            blockedSends.removeAll()
            passThroughCount = Int.max
            lock.unlock()
            for (data, isComplete, completion) in pending {
                inner.send(data, isComplete: isComplete, completion: completion)
            }
        }

        func cancel() {
            lock.lock()
            let pending = blockedSends
            blockedSends.removeAll()
            lock.unlock()
            for (_, _, completion) in pending {
                completion(MuxError.linkClosed)
            }
            inner.cancel()
        }
    }

    func testSOCKS5DNSTCPBoundsQueuedRepliesAndTimesOutBlockedWritesIncludingEOF() throws {
        let router = SOCKS5.Address.ipv4([192, 168, 1, 1], port: 53)

        // 1. Slow reader: 12 pipelined queries must never exceed 8 outstanding (1 sending + 7 queued).
        do {
            let startedIDs = Locked<[UInt16]>([])
            let dns = CellularDNSResolver(timeout: 2, maxConcurrentQueries: 16, starter: { _, fullname, _, _, queue, handler in
                if let prefix = fullname.split(separator: ".").first,
                   prefix.hasPrefix("q"),
                   let id = UInt16(prefix.dropFirst()) {
                    startedIDs.set(startedIDs.get() + [id])
                }
                let handle = FakeDNSHandle()
                queue.async {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: fullname, rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                }
                return .success(handle)
            })
            var config = SOCKS5Server.Configuration()
            config.listens = false
            config.strictCellular = true
            config.refuseLocalDestinations = true
            config.logsDestinations = false
            config.localDNSFallback = .deviceResolverOnly
            config.udpQueryTimeout = 5
            let server = SOCKS5Server(configuration: config, authenticator: nil, cellularDNS: dns, cellularInterfaceIndexProvider: { 14 })
            try server.start()
            defer { server.stop() }

            let (mac, phone) = MemoryStream.pair()
            let firstWriteBlocked = expectation(description: "first dns write blocked")
            // Allow SOCKS method reply (1 send) and CONNECT reply (1 send) to pass through.
            let throttledPhone = BlockedWriteStream(inner: phone, passThroughCount: 2) {
                firstWriteBlocked.fulfill()
            }
            server.accept(throttledPhone)
            let client = StreamClient(mac)
            client.send([5, 1, 0])
            XCTAssertEqual(Array(client.read(2)), [5, 0])
            client.send([5, 1, 0] + Array(router))
            XCTAssertEqual(Array(client.read(10).prefix(2)), [5, SOCKS5.Reply.succeeded])

            var burst = Data()
            for id in UInt16(1)...12 {
                burst.append(CellularDNS.frameTCP(DNSFixture.query(id: id, labels: ["q\(id)", "example", "com"], qtype: 1))!)
            }
            client.send(burst)
            wait(for: [firstWriteBlocked], timeout: 2)
            // Let the session read and resolve any remaining permitted queries while write 1 stays blocked.
            usleep(150_000)
            XCTAssertEqual(startedIDs.get().count, 8, "Must pause reads at 8 total outstanding (sending + queued + in-flight)")
            XCTAssertEqual(throttledPhone.blockedCount, 1)

            // Release all writes; remaining 4 queries must now resume and all 12 framed replies arrive.
            throttledPhone.releaseAllAndUnblock()
            var receivedIDs: Set<UInt16> = []
            for _ in 1...12 {
                let lenBytes = client.read(2)
                let respLen = Int(lenBytes[0]) << 8 | Int(lenBytes[1])
                let resp = client.read(respLen)
                receivedIDs.insert(DNSFixture.header(of: resp).id)
                XCTAssertEqual(DNSFixture.header(of: resp).an, 1)
            }
            XCTAssertEqual(receivedIDs, Set(UInt16(1)...12))
            XCTAssertEqual(startedIDs.get().count, 12)
            mac.cancel()
        }

        // 2. Blocked write after client EOF must still time out and close the session.
        do {
            let dns = CellularDNSResolver(timeout: 2, maxConcurrentQueries: 8, starter: { _, fullname, _, _, queue, handler in
                let handle = FakeDNSHandle()
                queue.async {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: fullname, rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 1]), ttl: 60))
                }
                return .success(handle)
            })
            var config = SOCKS5Server.Configuration()
            config.listens = false
            config.strictCellular = true
            config.refuseLocalDestinations = true
            config.logsDestinations = false
            config.localDNSFallback = .deviceResolverOnly
            config.udpQueryTimeout = 0.12
            let server = SOCKS5Server(configuration: config, authenticator: nil, cellularDNS: dns, cellularInterfaceIndexProvider: { 14 })
            try server.start()
            defer { server.stop() }

            let (mac, phone) = MemoryStream.pair()
            let blockedEOF = expectation(description: "eof reply write blocked")
            let throttledPhone = BlockedWriteStream(inner: phone, passThroughCount: 2) {
                blockedEOF.fulfill()
            }
            server.accept(throttledPhone)
            let client = StreamClient(mac)
            client.send([5, 1, 0])
            XCTAssertEqual(Array(client.read(2)), [5, 0])
            client.send([5, 1, 0] + Array(router))
            XCTAssertEqual(Array(client.read(10).prefix(2)), [5, SOCKS5.Reply.succeeded])

            client.send(CellularDNS.frameTCP(DNSFixture.query(id: 0x6001, labels: ["eof", "example", "com"], qtype: 1))!, isComplete: true)
            wait(for: [blockedEOF], timeout: 2)

            let deadline = Date().addingTimeInterval(2)
            while server.activeSessions > 0, Date() < deadline { usleep(10_000) }
            XCTAssertEqual(server.activeSessions, 0, "Blocked DNS-over-TCP write after EOF must time out")
        }
    }

    func testCellularDNSCancelQueriesForRetiredInterfaceLeavesNewInterfaceActive() {
        let handles = Locked<[(UInt32, FakeDNSHandle)]>([])
        let resolver = CellularDNSResolver(timeout: 2, maxConcurrentQueries: 8, starter: { index, _, _, _, _, _ in
            let handle = FakeDNSHandle()
            handles.set(handles.get() + [(index, handle)])
            return .success(handle)
        })
        defer { resolver.close() }

        let q1 = DNSFixture.query(id: 0x7001, labels: ["old", "example", "com"], qtype: 1)
        let q2 = DNSFixture.query(id: 0x7002, labels: ["new", "example", "com"], qtype: 1)
        let out1 = Locked<CellularDNSOutcome?>(nil)
        let done1 = expectation(description: "old interface cancelled")
        _ = resolver.resolve(query: q1, transport: .udp, interfaceIndex: 14, completionQueue: .global()) { outcome in
            out1.set(outcome)
            done1.fulfill()
        }
        let out2 = Locked<CellularDNSOutcome?>(nil)
        _ = resolver.resolve(query: q2, transport: .udp, interfaceIndex: 15, completionQueue: .global()) { outcome in
            out2.set(outcome)
        }

        let deadline = Date().addingTimeInterval(2)
        while resolver.inFlightCount < 2, Date() < deadline { usleep(2_000) }
        XCTAssertEqual(resolver.inFlightCount, 2)

        resolver.cancelQueries(forInterface: 14, rcode: .serverFailure)
        wait(for: [done1], timeout: 2)
        guard case .response(let fail1)? = out1.get() else { return XCTFail("Expected SERVFAIL for retired interface 14") }
        XCTAssertEqual(DNSFixture.header(of: fail1).flags2 & 0x0F, CellularDNSRCode.serverFailure.rawValue)
        XCTAssertNil(out2.get())
        XCTAssertEqual(resolver.inFlightCount, 1)
        XCTAssertEqual(handles.get().first(where: { $0.0 == 14 })?.1.cancelCount, 1)
        XCTAssertEqual(handles.get().first(where: { $0.0 == 15 })?.1.cancelCount, 0)
    }

    private final class PostDispatchBarrierStream: ByteStream, @unchecked Sendable {
        private let inner: MemoryStream
        private let armed = Locked(false)
        private let onReceive: @Sendable () -> Void
        var onTerminated: (@Sendable (Error?) -> Void)? {
            get { inner.onTerminated }
            set { inner.onTerminated = newValue }
        }

        init(inner: MemoryStream, onReceive: @escaping @Sendable () -> Void) {
            self.inner = inner
            self.onReceive = onReceive
        }

        func arm() {
            armed.set(true)
        }

        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
            if armed.exchange(false) {
                onReceive()
            }
            inner.receive(maximumLength: maximumLength, completion: completion)
        }

        func send(_ data: Data?, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
            inner.send(data, isComplete: isComplete, completion: completion)
        }

        func cancel() {
            inner.cancel()
        }
    }

    func testSOCKS5StopRestartRaceDoesNotEnqueueStaleCellularDNS() throws {
        let starts = Locked<[(UInt32, String)]>([])
        let dns = CellularDNSResolver(timeout: 2, maxConcurrentQueries: 8, starter: { index, fullname, rrtype, _, queue, handler in
            starts.set(starts.get() + [(index, fullname)])
            let handle = FakeDNSHandle()
            queue.async {
                if rrtype == CellularDNSRecordType.a.rawValue {
                    handler(.record(flags: CellularDNS.Flags.add, interfaceIndex: 0, fullname: fullname, rrtype: 1, rrclass: 1, rdata: Data([192, 0, 2, 88]), ttl: 60))
                } else {
                    handler(.error(CellularDNS.ErrorCode.noSuchRecord, interfaceIndex: 0))
                }
            }
            return .success(handle)
        })

        let enteredFirstSelection = DispatchSemaphore(value: 0)
        let releaseBarrier = DispatchSemaphore(value: 0)
        let pausedOnce = Locked(false)
        let released = Locked(false)
        let releaseFirstSelection = {
            if !released.exchange(true) {
                releaseBarrier.signal()
            }
        }

        var config = SOCKS5Server.Configuration()
        config.listens = false
        config.strictCellular = true
        config.refuseLocalDestinations = true
        config.logsDestinations = false
        config.localDNSFallback = .deviceResolverOnly
        let server = SOCKS5Server(
            configuration: config,
            authenticator: nil,
            cellularDNS: dns,
            cellularInterfaceIndexProvider: {
                if !pausedOnce.exchange(true) {
                    enteredFirstSelection.signal()
                    let waited = releaseBarrier.wait(timeout: .now() + 5)
                    XCTAssertEqual(waited, .success, "First cellular interface selection barrier timed out")
                }
                return 14
            }
        )
        try server.start()

        let (oldMac, oldPhone) = MemoryStream.pair()
        defer {
            releaseFirstSelection()
            oldMac.cancel()
            server.stop()
        }

        // Synchronize on the resolver queue right after dispatch and before async close() runs,
        // so an unfixed submission cannot be masked by ticket cancellation winning the race.
        let wrappedOldPhone = PostDispatchBarrierStream(inner: oldPhone) {
            _ = dns.inFlightCount
        }
        let oldSessionClosed = expectation(description: "old session closed")
        let oldClosedOnce = Locked(false)
        oldMac.onTerminated = { _ in
            if !oldClosedOnce.exchange(true) {
                oldSessionClosed.fulfill()
            }
        }

        server.accept(wrappedOldPhone)
        let oldClient = StreamClient(oldMac)
        oldClient.send([5, 1, 0])
        XCTAssertEqual(Array(oldClient.read(2)), [5, 0])
        oldClient.send([5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Array(oldClient.read(10).prefix(2)), [5, SOCKS5.Reply.succeeded])

        let router = SOCKS5.Address.ipv4([192, 168, 1, 1], port: 53)
        let qStale = DNSFixture.query(id: 0x8001, labels: ["stale", "example", "com"], qtype: 1)
        oldClient.send(SOCKS5.frameDatagram(address: router, payload: qStale))
        guard enteredFirstSelection.wait(timeout: .now() + 2) == .success else {
            return XCTFail("Timed out waiting for first cellular interface selection")
        }

        server.stop()
        try server.start()
        wrappedOldPhone.arm()
        releaseFirstSelection()

        wait(for: [oldSessionClosed], timeout: 2)
        _ = dns.inFlightCount
        XCTAssertEqual(starts.get().count, 0, "Stale paused session must not enqueue DNS queries after stop/start")

        let (liveMac, livePhone) = MemoryStream.pair()
        defer { liveMac.cancel() }
        server.accept(livePhone)
        let liveClient = StreamClient(liveMac)
        liveClient.send([5, 1, 0])
        XCTAssertEqual(Array(liveClient.read(2)), [5, 0])
        liveClient.send([5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Array(liveClient.read(10).prefix(2)), [5, SOCKS5.Reply.succeeded])

        let qLive = DNSFixture.query(id: 0x8002, labels: ["live", "example", "com"], qtype: 1)
        liveClient.send(SOCKS5.frameDatagram(address: router, payload: qLive))
        let head = liveClient.read(3)
        guard head.count == 3 else {
            return XCTFail("Expected 3-byte UDP frame header for live session")
        }
        let len = Int(head[0]) << 8 | Int(head[1])
        XCTAssertEqual(liveClient.read(router.count), router)
        let reply = liveClient.read(len)
        guard reply.count == len, len >= 12 else {
            return XCTFail("Expected \(len)-byte DNS reply for live session, got \(reply.count)")
        }
        XCTAssertEqual(DNSFixture.header(of: reply).id, 0x8002)
        XCTAssertEqual(DNSFixture.header(of: reply).an, 1)
        XCTAssertEqual(starts.get().map(\.0), [14])
        XCTAssertEqual(starts.get().map(\.1), ["live.example.com."])
    }
}
