# Native Ethernet data plane: terminate on the Mac

**Status: offline IPv4 TCP and UDP seams pass on macOS. No provider data plane is activated.**
On the Mac, a bounded virtual Ethernet endpoint can consume Ethernet frames in an ordinary userspace network stack. Across the authenticated Topspot session, the phone still sees only its existing SOCKS command and application data. The Mac reconstructs reply frames. There is no new raw Ethernet or raw IP channel, physical LAN bridge, phone VPN, or carrier-policy change.

```text
Mac app -> virtual Ethernet -> Mac-owned userspace stack -> TCP byte stream / UDP datagram
  -> existing authenticated Topspot Mux SOCKS admission -> iPhone's existing outbound relay
  -> existing reply byte stream / datagram -> Mac-owned stack -> virtual Ethernet -> Mac app
```

## Candidate selection

| Candidate | Licence and actual boundary | Decision |
| --- | --- | --- |
| [lwIP 2.2.1](https://github.com/lwip-tcpip/lwip/tree/77dcd25a72509eb83f72b033d219b1d40cd8eb95) | [BSD-3-Clause](https://github.com/lwip-tcpip/lwip/blob/77dcd25a72509eb83f72b033d219b1d40cd8eb95/COPYING). Public `netif_add`, `ethernet_input`, `netif.linkoutput`, `udp_bind`/`udp_recv`/`udp_sendto_if`, `tcp_bind_netif` and raw callback API. Serial C callbacks can integrate without a TAP/tun descriptor. | Best first Mac experiment: stock C compiled with Apple Clang. Established TCP/IP implementation; *not* a general transparent destination adapter. The fixtures bind one assigned IPv4 destination per scenario and one fixed port per transport. Production must validate original-destination interception and the reply source, not substitute the virtual gateway address for every host. |
| [smoltcp](https://github.com/smoltcp-rs/smoltcp) | [0BSD](https://github.com/smoltcp-rs/smoltcp/blob/v0.12.0/LICENSE-0BSD.txt). In-memory `Device`, `Medium::Ethernet`, `Interface` and `SocketSet`. `any_ip` plus per-endpoint listeners still needs explicit flow admission/socket lifecycle, particularly IPv6 and UDP. | Viable independent comparison; new Rust compiler/FFI and cross-build packaging needed. Not built on this Mac in this pass. |
| [gVisor netstack](https://gvisor.dev/docs/architecture_guide/networking/) | [Apache-2.0](https://github.com/gvisor/gvisor/blob/master/LICENSE). Stand-alone stack with Go channel-backed link endpoints and TCP/UDP forwarder interfaces, not limited to a Linux TAP attachment. Upstream warns the independent API has no stable module-version guarantees. | Compare transparent interception and bounded queues if lwIP cannot provide the required public seam. New Go/C integration, version/source pin and Darwin extension viability need validation. Not built on this Mac in this pass. |
| [HEV](https://github.com/heiher/hev-socks5-tunnel) | MIT main component; the repo's HEV bundle also includes lwIP and other separately licensed components. `Vendor/HevSocks5Tunnel/include/hev-main.h` exposes configured `tun_fd`, not an Ethernet frame callback. See [vendor notices](../Vendor/HevSocks5Tunnel/LICENSES.md). | Keep its existing L3 feature independent. No bridge around private Apple descriptors; neither unversioned vendor symbols nor a tun FD reinterpretation are supported Ethernet APIs. |

Stock lwIP handles MAC/ARP and IP/UDP checksum and framing here; no new TCP/IP implementation. A future Mac adapter must use an upstream-supported capture/flow boundary that preserves original destinations. It must bound per-flow and aggregate memory, enforce the route/destination allowlist before admitting a connection, apply backpressure, retain independent generation/cancellation across peer replacement, and fail closed. Use the existing SOCKS CONNECT and UDP-forwarding command 5; do not substitute standard UDP ASSOCIATE without a separate interoperability review.

## Reproduce without networking

An operator obtains the [official lwIP mirror release archive](https://codeload.github.com/lwip-tcpip/lwip/tar.gz/refs/tags/STABLE-2_2_1_RELEASE) outside the checker. Annotated tag `STABLE-2_2_1_RELEASE` peels to `77dcd25a72509eb83f72b033d219b1d40cd8eb95`. The exact compressed bytes have SHA-256 `ce0b7461c0ad9602c376f0bf07c5eb7253b48c7bf66f011c6bf3e2a96731c539`. No source, binary or compiler is fetched by the test; the checker refuses any other file and extracts only regular source/notice paths into a temporary directory. No third-party source or binary is committed or added to the shipping build by this harness. Preserve upstream source and binary notices if a separately reviewed production build vendors lwIP.

```sh
PYTHONDONTWRITEBYTECODE=1 python3 tools/mac-local-ethernet/check.py --lwip-archive /path/to/lwip-STABLE-2_2_1_RELEASE.tar.gz
```

The checker uses Apple Clang, Swift with `Network` type definitions, and Python 3.9+. C confines both fixtures to serialized in-process Ethernet links, fixed MACs/RFC 5737 documentation addresses and one flow per protocol. UDP permits one pending receipt and payloads up to 512 bytes. TCP uses two lwIP Ethernet netifs, four frame slots per netif, a bounded pump, and payloads up to 256 bytes. Clang linked the same unpublished test executable with no host networking APIs on the C side. The test uses an independent Python generator for expected raw frame bytes. The test runs real `Mux` and `RecordByteStream` with production iPhone mux admission and extracted production SOCKS accept, greeting, command dispatch and UDP frame decoder. Only the post-admission destination is scripted; this is neither an iPhone build/run of the whole gateway nor a carrier capture. `peerWiFi` in the fixture is an in-memory test label. Current control proof is synthetic; the test verifies the production admission check, not actual pairing/cryptographic protection.

ARP returns locally and never enters SOCKS. For UDP, the existing command-5 channel carries only destination plus application payload; the test checks the original endpoint and exact local Ethernet reply bytes. For TCP, both lwIP connection callbacks must fire, both local Ethernet directions must emit TCP frames, and the receiving lwIP endpoint must expose exact app bytes after a normal SOCKS CONNECT request through the same admission. The payload is synthetic, not TLS. Negative cases include an unknown raw channel, raw bytes rejected as a SOCKS greeting, missing current control proof, wrong UDP destination or port, oversized UDP request/return, wrong UDP return endpoint, duplicate UDP reply and a wrong CONNECT port rejected by the scripted endpoint.

The separate strict frame-parser experiment (159 assertions) is only a parser and tuple check. It is not a general link stack, transport or product entry point:
```sh
tmp="$(mktemp -d)"
swiftc tools/ethernet-frame-fixture/FrameBoundary.swift tools/ethernet-frame-fixture/main.swift -o "$tmp/check"
"$tmp/check"
```

## Release gates not opened by this result

- [Apple NEEthernetTunnelProvider](https://developer.apple.com/documentation/networkextension/neethernettunnelprovider) is the public Mac L2 provider type. The public [packet-flow APIs](https://developer.apple.com/documentation/networkextension/NEPacketTunnelFlow) do not expose an FD. On a signed, separately authorized Mac probe, verify actual frame layout, protocol-family metadata, padding/FCS, and which interface the operating system exposes; do not derive ownership from an assumed interface name. Validate policy/supportability for the Mac-local termination plus remote SOCKS architecture with [Apple TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) before enabling it. An existing authenticated remote phone relay is not by itself proof of Apple acceptance.
- Translate only explicitly eligible destinations. No arbitrary LAN, broadcast, multicast or protected DNS egress. Do not announce a default route until constrained provider, flow and OS evidence exists. Maintain explicit allowed upstream sockets and test loop prevention and bounded recovery during uplink loss. Restore original routes, DNS, interfaces, and app state on stop/failure; no unrelated networking modifications.
- No TCP load/retransmission/shutdown behavior, IPv6/ND, DHCP, DNS/QUIC, ICMP/PMTU, fragments, packet flow integration, signed provider registration, hardware or regular browsing acceptance is established by this harness. The in-memory TCP and UDP fixtures do not prove transparent arbitrary-destination support. The first live gate, after separate authorization and entitlement checks, is an ordinary Mac app's HTTPS over existing SOCKS CONNECT through the Mac virtual interface and the paired phone relay, with independently verified egress and cleanup. Neither offline fixture satisfies it.
