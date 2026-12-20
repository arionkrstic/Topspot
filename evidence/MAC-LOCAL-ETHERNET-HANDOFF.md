# Mac-local Ethernet: engineering handoff

**Not enabled.** Fixed-target IPv4 TCP and UDP fixtures show that a Mac-local userspace stack can terminate Ethernet and use the existing SOCKS relay seam, but no supported, deployable macOS Ethernet ingress has been established for this architecture. The ordinary app is still relay-only. An older cross-device raw-frame design is retired; there is no new phone protocol.

## What changed

- **Mac owns the data plane.** Pinned lwIP handled Ethernet/ARP and IPv4 locally. Two local lwIP TCP endpoints completed a TCP handshake, opened existing SOCKS CONNECT, and exchanged exact application bytes both ways. One UDP test crossed existing SOCKS command 5 and reconstructed the independent expected Ethernet reply. Neither case implements transparent arbitrary destinations, IPv6/ND, full TCP lifecycle, or a real OS ingress. The in-memory harness preserves exact application payloads and reconstructs the expected local Ethernet return frame. Missing authenticated-control state, proof/endpoint mismatches, malformed replies, oversize data, duplicate returns and raw frames on either an unnegotiated or normal SOCKS channel are refused by the focused fixtures. The synthetic peer and generated test bytes are not evidence of a phone radio or socket.
- **Mac owns DNS.** The scoped adapter passed 86 checks including ordinary client-side UDP/TCP framing over local socketpairs and an explicitly owned transaction double. Protected and unknown scope cannot dial the public backend; an ordinary system lookup stays unproved. Forty-four additional checks exercise the separate, disabled-by-default DoH policy and adapter. No actual upstream DNS or TLS connection was tested.
- **Mac waits for real local attachment.** Nine attachment-transition pairs and 1,144 menu/relay cases passed. A queued or stale Mux resume cannot light the ready indicator or retain an opt-in DNS lease. The receipt does not establish a remote acknowledgement or cellular egress. The stock iPhone gateway/WidgetKit, inherited Mux/SOCKS wire sources and the Apple app project configuration match the public baseline.
- **Apple start intentionally refuses.** The separate unsigned, embedded Ethernet provider compiled and denied five start scenarios before applying any settings, with five stop completions. Review the [documented support limits](../docs/ETHERNET-CANDIDATE.md): open documentation describes a link-layer tunnel client, not a local packet terminator with a remote SOCKS backend. A signed package, documented API or different Settings label would not by itself resolve that use-case mismatch.
- **Recovery is independently checked in fixtures.** Seven pure candidate gate tests, eight acceptance-schema tests, five passive comparison fixtures and 66 legacy-coexistence assertions passed. No app was installed or launched, no system network configuration was changed, and no actual coexistence or restoration was observed.


## Apple builds and reproducibility

The exact shipping source at `03d1a40eb395dc59f245f0c0593a205a6afb1eec` built unsigned for Mac, iPhone Simulator and generic iPhoneOS on arm64 macOS 27.0.1, Xcode 27.2 (27B52). All three logs explicitly said BUILD SUCCEEDED, and all three actual executable/bundle audits passed (including the Mac helper and iPhone widgets). The corrected cumulative source at `8feaa07d53742d170565cf3d29a82525ae3f53fb` differs only in isolated fixture paths and Markdown. Both TCP/UDP tests passed at that exact code commit. No signing, provisioning, simulator boot, installation or activation was performed.

From a clean source archive on Mac with Xcode and XcodeGen:

- `python3 tools/apple-smoke.py --device-sdk` builds normal unsigned targets and checks their actual products. The integration used the same product checker and unsigned schemes, one build job and cached packages.
- `sh Spikes/EthernetProvider/check.sh` and `swift test -j 1 --package-path Spikes/EthernetCandidate` check the separate Apple constructor/lifecycle and coordinator.
- Follow [data-plane reproduction](../docs/ETHERNET-DATAPLANE.md) to supply a user-selected, pinned lwIP archive to the isolated harness. Its bytes are checked before extraction and it does not download or install anything itself.
- `sh tools/tests/mac-local-dns/check.sh`, `sh tools/tests/ethernet-dns/check.sh`, and `sh tools/tests/topspot-macos/native-menu/test.sh` check the resolver, optional DoH policy and relay readiness without starting a production provider.
- `python3 -B tools/ethernet-acceptance/test_check.py`, `python3 -B tools/tests/test_mac_network_comparison.py` and `python3 -B tools/test-native-coexistence.py` verify synthetic evidence and rollback expectations. The [attended checklist](ETHERNET-ACCEPTANCE.md) is a future test protocol, not permission to run it.

## What is still blocked

No supported host Ethernet attachment, effective signed deployment, general destination capture, real device path, independently observed cellular reply, ordinary system lookup, IPv6/ND, QUIC, Tailscale coexistence or actual restoration was proved. Do not install the current probe or switch on routing. Confirm an Apple-supported ingress for this exact scope before a separately authorized one-route test with physical access and a recovery path. Keep foreign DNS/VPN settings intact. A transparent flow proxy is a separate product option, not a replacement for Ethernet without approval. No operational rollback is needed today.
