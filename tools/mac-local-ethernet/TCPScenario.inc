// Fresh TCP flow, same in-memory existing authenticated-channel stand-in.
// lwIP simulates both local Ethernet endpoints. No TLS, radios or remote sockets.
require(tcp_fixture_start() == 1 && tcp_fixture_frames(1) >= 2 && tcp_fixture_frames(0) >= 1,
        "stock lwIP TCP did not complete a two-sided Ethernet handshake")
let greetingTCP = Data([SOCKS5.version, 1, SOCKS5.Method.none])
let wrongConnect = mac.open(port: MuxSession.socksPort, requireActiveTransport: true)
let wrongConnectRead = Receipt()
wrongConnectRead.scan(wrongConnect)
wrongConnect.send(greetingTCP, isComplete: false) { _ in }
awaitUntil("alternate-port greeting did not respond", { wrongConnectRead.state.0.count >= accepted.count })
let invalidDestination = SOCKS5.Address.ipv4([198, 51, 100, 1], port: 444)
wrongConnect.send(Data([SOCKS5.version, SOCKS5.Command.connect, 0]) + invalidDestination,
                  isComplete: false) { _ in }
let refused = accepted + SOCKS5.reply(SOCKS5.Reply.notAllowed)
awaitUntil("alternate CONNECT port did not fail closed", { wrongConnectRead.state.0.count >= refused.count })
require(wrongConnectRead.state.0 == refused && server.prefixes == [RelayWire.endpoint + payload],
        "unexpected CONNECT reached the scripted application endpoint")
wrongConnect.cancel()

let tcp = mac.open(port: MuxSession.socksPort, requireActiveTransport: true)
let tcpRead = Receipt()
tcpRead.scan(tcp)
tcp.send(greetingTCP, isComplete: false) { require($0 == nil, "TCP fixture greeting send failed") }
awaitUntil("TCP fixture SOCKS greeting stalled", { tcpRead.state.0.count >= accepted.count })
require(tcpRead.state.0 == accepted, "TCP fixture SOCKS greeting did not match")
let connectRequest = Data([SOCKS5.version, SOCKS5.Command.connect, 0]) + RelayWire.tcpEndpoint
tcp.send(connectRequest, isComplete: false) { require($0 == nil, "SOCKS CONNECT send failed") }
awaitUntil("SOCKS CONNECT did not reach a scripted endpoint", { tcpRead.state.0.count >= header.count })
require(tcpRead.state.0 == header, "SOCKS CONNECT reply did not match server response")

let beforeHostFrames = tcp_fixture_frames(1)
let tcpRequestSent = Fixtures.tcpRequest.withUnsafeBufferPointer {
    tcp_fixture_send(1, $0.baseAddress, $0.count)
}
let tcpPayload = take(capacity: 256) { tcp_fixture_take(0, $0, $1) }
require(tcpRequestSent == 1 && tcp_fixture_frames(1) > beforeHostFrames &&
        tcpPayload == Fixtures.tcpRequest, "Mac-side TCP did not consume exact stream payload from Ethernet")
tcp.send(Data(tcpPayload), isComplete: false) { require($0 == nil, "TCP payload forward failed") }
awaitUntil("scripted SOCKS CONNECT endpoint did not return app bytes",
           { tcpRead.state.0.count >= header.count + Fixtures.tcpResponse.count })
let tcpReply = Array(tcpRead.state.0.dropFirst(header.count))
require(tcpReply == Fixtures.tcpResponse &&
        server.prefixes == [RelayWire.endpoint + payload, RelayWire.tcpEndpoint + Data(tcpPayload)] &&
        phone.socks.admissions == 4, "TCP relay endpoint or stream changed")
let beforeServiceFrames = tcp_fixture_frames(0)
let tcpResponseSent = tcpReply.withUnsafeBufferPointer { tcp_fixture_send(0, $0.baseAddress, $0.count) }
require(tcpResponseSent == 1 && tcp_fixture_frames(0) > beforeServiceFrames &&
        take(capacity: 256) { tcp_fixture_take(1, $0, $1) } == Fixtures.tcpResponse,
        "Mac-side lwIP TCP did not reconstruct exact reply stream via Ethernet")
tcp.cancel()
print("PASS: stock lwIP ran both ends of an in-memory Ethernet TCP handshake and exchanged exact payloads via existing production SOCKS CONNECT/Mux and a scripted peer. This is not TLS/device evidence.")
