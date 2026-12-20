import OfflineEthernetFixture

enum Fixtures {
    // GOLDEN FIXTURES
}

enum RelayWire {
    static let tcpEndpoint = SOCKS5.Address.ipv4([198, 51, 100, 1], port: 443)
    static let endpoint = SOCKS5.Address.ipv4(Fixtures.gatewayIP, port: 9000)
    static func frame(payload: Data) -> Data { SOCKS5.frameDatagram(address: endpoint, payload: payload) }
}

func take(capacity: Int, _ body: (UnsafeMutablePointer<UInt8>?, Int) -> Int) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: capacity)
    let n = buffer.withUnsafeMutableBufferPointer { body($0.baseAddress, $0.count) }
    return Array(buffer.prefix(n))
}
func ingress(_ frame: [UInt8]) -> Bool {
    frame.withUnsafeBufferPointer { fixture_input($0.baseAddress, $0.count) == 1 }
}
func reply(_ payload: [UInt8]) -> Bool {
    payload.withUnsafeBufferPointer { fixture_reply_udp($0.baseAddress, $0.count) == 1 }
}
func deliverRelayResponse(_ wire: Data) -> Bool {
    let b = Array(wire)
    guard (10...522).contains(b.count) else { return false }
    let n = (Int(b[0]) << 8) | Int(b[1]), h = Int(b[2])
    guard n > 0, n <= 512, h == 10, b.count == h + n,
          Data(b[3..<h]) == RelayWire.endpoint else { return false }
    return reply(Array(b[h...]))
}
func linkOutput() -> [UInt8] { take(capacity: 1514, fixture_take_link) }
func udpPayload() -> [UInt8] { take(capacity: 512, fixture_take_udp) }

let gate = FrameBoundary(hostMAC: Fixtures.host, nextHopMAC: Fixtures.gateway, host4: Fixtures.hostIP,
                         host6: [0x20,1,0xd,0xb8] + [UInt8](repeating: 0, count: 11) + [2],
                         remote4: Fixtures.gatewayIP,
                         remote6: [0x20,1,0xd,0xb8] + [UInt8](repeating: 0, count: 11) + [1],
                         mtu: 1500)!
require(fixture_init() == 1, "stock lwIP netif failed")
require(!reply(Fixtures.response), "unsolicited application response created a frame")
require(ingress(Fixtures.arpQuery) && linkOutput() == Fixtures.arpReply, "ARP was not resolved locally by lwIP")
require(udpPayload().isEmpty, "ARP yielded an app payload")
require((try? gate.openFlow(Fixtures.badDestination)) == nil, "off-allowlist IPv4 destination was admitted")
require((try? gate.openFlow(Fixtures.query.dropLast().map { $0 })) == nil, "truncated UDP frame was admitted")
require(ingress(Fixtures.badPort) && udpPayload().isEmpty, "unbound UDP port yielded an app payload")
require(ingress(Fixtures.tooLarge) && udpPayload().isEmpty, "over-budget lwIP payload yielded app bytes")
require(linkOutput().isEmpty, "rejected inputs produced output")
let receipt = try gate.openFlow(Fixtures.query)
require(ingress(Fixtures.query), "lwIP did not consume exact Ethernet fixture")
let payload = Data(udpPayload())
require(payload == Data(Fixtures.request), "real lwIP did not expose exact application data")
require(udpPayload().isEmpty && linkOutput().isEmpty, "duplicate application bytes or premature reply")

// Compose production iPhone mux admission with the file's real SOCKS accept,
// greeting, request/dispatch and datagram parsing. Replace only phone networking.
// The in-memory control proof fixture does not test pairing/authentication itself.
let server = SOCKS5Server(handshakeTimeout: 1.5)
phone.socks.perform = { server.accept($0) }
let pair = wire(.peerWiFi)
phone.install(.peerWiFi, pair.1) { _ in require(false, "unexpected fresh resume") }
mac = Mux(transport: pair.0, isOpener: true, queue: macQueue,
          sessionID: phone.mux!.sessionID, resumable: true)
mac.start()

let rawChannel = mac.open(port: 64917, requireActiveTransport: true)
let denied = Receipt()
denied.scan(rawChannel)
awaitUntil("production gateway did not refuse raw protocol port", { denied.state.1 })
require(denied.state.2 && denied.state.0.isEmpty && phone.socks.admissions == 0,
        "raw protocol unexpectedly reached SOCKS")
phone.controlConnected = false
let unauthenticated = mac.open(port: MuxSession.socksPort, requireActiveTransport: true)
let noProof = Receipt()
noProof.scan(unauthenticated)
awaitUntil("current control proof was not checked", { noProof.state.1 })
require(noProof.state.2 && noProof.state.0.isEmpty && phone.socks.admissions == 0,
        "missing current control proof unexpectedly admitted SOCKS")
phone.controlConnected = true
let notSOCKS = mac.open(port: MuxSession.socksPort, requireActiveTransport: true)
let invalidGreeting = Receipt()
invalidGreeting.scan(notSOCKS)
notSOCKS.send(Data(Fixtures.query), isComplete: false) { _ in }
awaitUntil("raw frame on the SOCKS channel was not refused", { invalidGreeting.state.1 })
require(invalidGreeting.state.0.isEmpty && server.prefixes.isEmpty && phone.socks.admissions == 1,
        "raw frame was accepted as a SOCKS greeting")

let flow = mac.open(port: MuxSession.socksPort, requireActiveTransport: true)
let capture = Receipt()
capture.scan(flow)
let hello = Data([SOCKS5.version, 1, SOCKS5.Method.none])
flow.send(hello, isComplete: false) { require($0 == nil, "greeting send failed") }
let accepted = Data([SOCKS5.version, SOCKS5.Method.none])
awaitUntil("SOCKS greeting stalled", { capture.state.0.count >= accepted.count })
require(capture.state.0 == accepted, "real SOCKS greeting rejected")

let command = Data([SOCKS5.version, SOCKS5.Command.forwardUDP, 0]) + RelayWire.endpoint
flow.send(command, isComplete: false) { require($0 == nil, "UDP forwarding command send failed") }
let header = accepted + SOCKS5.reply(SOCKS5.Reply.succeeded)
awaitUntil("SOCKS UDP forwarding did not respond", { capture.state.0.count >= header.count })
require(capture.state.0 == header, "SOCKS command was not accepted")

let wireRequest = RelayWire.frame(payload: payload)
require(wireRequest.range(of: Data(Fixtures.host)) == nil &&
        wireRequest.range(of: Data(Fixtures.query.dropFirst(14))) == nil, "raw Ethernet reached wire fixture")
flow.send(wireRequest, isComplete: false) { require($0 == nil, "relay datagram send failed") }
let wantReply = RelayWire.frame(payload: Data(Fixtures.response))
awaitUntil("in-memory relay did not return complete UDP data", { capture.state.0.count >= header.count + wantReply.count })
let actual = Data(capture.state.0.dropFirst(header.count))
require(actual == wantReply && server.prefixes == [RelayWire.endpoint + payload] && phone.socks.admissions == 2,
        "incorrect SOCKS address, size, app bytes, or gateway admission")

// Scope exact response bounds and endpoint before writing anything to lwIP.
let wrong = SOCKS5.Address.ipv4([192, 0, 2, 3], port: 9000)
require(!deliverRelayResponse(SOCKS5.frameDatagram(address: wrong, payload: Data(Fixtures.response))),
        "wrong endpoint created local output")
require(!deliverRelayResponse(Data(actual.dropLast())), "truncated SOCKS response reached lwIP")
require(!deliverRelayResponse(RelayWire.frame(payload: Data(repeating: 0, count: 513))),
        "over-budget return corrupted local slot")
require(linkOutput().isEmpty && deliverRelayResponse(actual), "lwIP UDP output path failed")
let reconstructed = linkOutput()
require(reconstructed == Fixtures.roundTrip &&
        (try? gate.returnFrame(Array(reconstructed.dropFirst(14)), matching: receipt)) == reconstructed,
        "local lwIP Ethernet reply disagrees with independent bytes/flow")
require(!deliverRelayResponse(actual) && linkOutput().isEmpty, "duplicate response was reconstructed")
flow.cancel()
// MAC-LOCAL TCP SCENARIO
mac.close(); phone.stop()

print("PASS: stock lwIP local ARP, IPv4/UDP parsing and exact Ethernet reconstruction; production Topspot SOCKS command 5/Mux carried only application data in both directions. Raw channels/greetings, missing proof and bad return frames denied; no live egress.")
