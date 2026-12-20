# Build decision: Ethernet and TCP/IP stay on the Mac

**The ordinary application is relay-only. The approved Ethernet design terminates all link and network protocols on the Mac; the iPhone does not receive raw packets.** Earlier remote-frame research is superseded and its transport fixture has been removed from this candidate. Nothing was installed or routed.

## Starting state and changes deliberately not imported

The comparison uses the actual Passthrough tree at `c5096aef10e6503a26e3ed9f977a47b51f412022` and Topspot at `8237b9d2cb1429047cb87af52d341bc33b19d182`. The local direct checkout remained detached: zero staged, eleven modified tracked paths, three untracked local build/configuration files. The installed Mac app reported 0.1.0 (1), with a team signature but neither an embedded system extension nor the required effective entitlements for this path. It is not the same sandbox profile as the default source target; a version string cannot identify its exact source. The actual host was macOS 27.0.1, arm64; Xcode 27.2 (27B52). No account identifiers, host logs, captures or personal signing files are part of this branch.

| Local change inspected read-only | Decision |
|---|---|
| Stronger failed-activation receipt in lifecycle, app-client, helper and regression | Carry forward the *invariant*: preserve ownership across partial starts and do not adopt a reused name. The new session gate requires both configuration identity and operation generation. Do not transplant a helper's interface-name/UUID exchange into NE. |
| Initial election retries and more specific split-DNS/route failure reasons; two updated fixtures | Preserve the observed failure as evidence and the requirement to report conflict. Do not port manual route election into an Apple-owned configuration. |
| Dependency lock change, local direct-build configuration, entitlements, helper registration check and app entry point | Not copied. They are not transferable evidence of a signed Ethernet capability; do not replace the installed binary or invoke its verification mode. |

## What exists, by symbol

| Stage | Actual source | Consequence |
|---|---|---|
| Baseline system router | `macOS/App/Session/SessionCoordinator.swift`: `connect`, `bringTunnelUp`, `teardown`. `macOS/Helper/TunnelEngine.swift`: `start`, `openUTun`, `publishNetworkService`, `stop`. Both files are unchanged between the two starting trees. | Root-managed utun, HEV child, split route commands, temporary published service. A user-visible service entry is not proof of Ethernet. Not used by the new provider. |
| Existing Topspot comparison | `Topspot/macOS/RouteTrial.swift` and `NativeRouteSession` dispatch to `RoutingHelperClient`. `Topspot/RoutingHelper/main.swift`: `startNativeSession`; `Tunnel.swift`: `TrialTunnel.start` and HEV; `NativeRouteCoexistence` and `NativeDNSVerification`. | Distinct from the inherited helper. Default host is relay-only. Experimental build flag selects a legacy comparison explicitly; not an automatic recovery path. |
| Existing true relay | Mac `LoopbackProxyListener` → `LocalProxy` → authenticated session and `Mux` over the agreed BLE, peer Wi-Fi or supported USB data link. iOS `GatewayController` passes admitted mux streams to `SOCKS5Server.accept`. | TCP CONNECT and command-5 UDP-in-TCP are application flows. `strictCellular`, `refuseLocalDestinations`, and `.deviceResolverOnly` remain enabled in the foreground iPhone gateway. Upstream `SOCKS5.swift` and `DNSRedirect.swift` were modified in Topspot; do not infer physical carrier or general UDP from configuration. Replies return on the originating mux stream. |
| Old LinkProbe | `Spikes/LinkProbe/Tunnel/ProbeTunnelProvider.swift` and its README describe an iOS/iPad IP packet-tunnel/hotspot reachability test with listeners. | Not the Mac Ethernet ingress API, nor needed by the unchanged iPhone socket relay. Left isolated and unrun. |
| New components | [Real Ethernet provider product](../Spikes/EthernetProvider/README.md); [frame contract, HEV and stack boundary](ETHERNET-DATAPLANE.md); `Spikes/EthernetCandidate` single-owner session coordinator; [verification and rollback evidence](../evidence/ETHERNET-ACCEPTANCE.md). | The probes are not shipping settings owners. They cannot silently take a route or override the user's existing VPN. |

## Corrected data and control paths

    ordinary Mac application
      → macOS system resolver and network stack
      → documented, app-owned virtual Ethernet ingress             [deployment/use case blocked]
      → Mac-local Ethernet/ARP and IPv6 neighbor discovery, TCP/IP and scoped DNS
      → owned Mac translation to stock SOCKS CONNECT / UDP datagrams
      → authenticated Topspot mux on the selected BLE, peer Wi-Fi or USB underlay
      → unchanged iPhone socket relay, subject to existing cellular/destination policy
      → replies on originating SOCKS stream
      → Mac-local TCP/IP stack reconstructs the matching return frame
      → same owned virtual Ethernet ingress → application

Neither the iPhone nor the transport learns the Mac's Ethernet frames, ARP or neighbor advertisements, or original IP datagrams. Mac stack maintenance (e.g. neighbor state, TCP receive windows, outbound backpressure and DNS transaction ownership) stays on the Mac. Capturing and assembling bytes is not proof of an established TCP connection, valid DNS policy, or a complete stack. Before any live use, prove that scoped routes and exclusions protect private or VPN traffic. The separate [wire DoH candidate](../tools/tests/ethernet-dns/README.md) retains explicit destination/suffix consent, no direct fallback and current-scope proof; it is not the default system resolver.

**One settings owner.** The pure candidate gate demands documented supported Mac Ethernet ingress, the appropriate effective signing, the reviewed Mac-local stack, an authenticated stock socket-relay lease, and compatible route/DNS policy and consent before proposing a start. Its receipt binds configuration ID, generation and selected relay underlay; a documented supported ingress, observed local reconstructed return frame and exact attributed ordinary SOCKS flow are distinct observations. Loss or replacement invalidates that candidate settings lease; never touch a foreign route, silently retry via a different policy, or fall back to the old root helper. Unchanged approved relay underlay selection remains independent. Physical restoration requires independent observed state, not a reused interface name. Real settings ownership and crash-recovery receipt persistence are not implemented by this pure gate.

## Why the Apple ingress remains blocked

| Public route examined | Actual documented fit |
|---|---|
| [NEEthernetTunnelProvider](https://developer.apple.com/documentation/networkextension/neethernettunnelprovider), [Apple packet-tunnel overview](https://developer.apple.com/documentation/networkextension/packet-tunnel-provider), [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) | Ethernet API is the client for a custom link-layer tunneling protocol, inheriting from the packet-tunnel provider. Apple expects packet-tunnel clients to send packets to a VPN server, not terminate them and re-originate socket flows; the stock iPhone SOCKS server is a relay, not a compatible packet VPN endpoint. |
| [Apple DTS discussion on local packet termination](https://developer.apple.com/forums/thread/844482) | DTS describes userspace-stack-to-socket reassembly as technically possible but unsupported in their no-remote-VPN example. Topspot's exact remote SOCKS case is not named. We infer it does not fulfill the documented packet-tunnel role; we do not infer an OS hard ban, entitlement decision or App Review rejection. Keep this probe fail-closed rather than injecting packets or disguising the design as a VPN. |
| [TN3134 deployment](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment) | A direct-distribution packet tunnel can use the properly provisioned macOS system-extension form. Signed/provisioned eligibility alone does not approve the data model or prove the service looks like a plugged-in Ethernet adapter in Network Settings. |
| [vmnet](https://developer.apple.com/documentation/vmnet) and [DriverKit Ethernet](https://developer.apple.com/documentation/networkingdriverkit/iousernetworkethernet) | Guest VM Ethernet and hardware-matched driver APIs, respectively. Neither is an established software-only host Ethernet ingress for this product. |
| [NETransparentProxyProvider](https://developer.apple.com/documentation/networkextension/netransparentproxyprovider) | A different, documented macOS flow-level choice. It is not Ethernet and does not supply MAC/ARP/ND. Its settings ignore DNS/proxy fields and declining a matched flow allows direct handling. Needs separate owner choice and independent fail-closed, DNS and coexistence evidence. No silent substitute. |

Downstream developments must be confined to safe Mac-local evidence where practical: qualify realistic stack packet/flow state and deterministic, session-bound stock SOCKS return; prove scoped DNS without replacing the machine resolver; preserve private addresses, Tailscale and unrelated VPN settings. If a documented supported Mac Ethernet ingress is confirmed for this architecture and an effective signing path established, seek separate approval for one bounded, attended host-route trial, then use the [acceptance checklist](../evidence/ETHERNET-ACCEPTANCE.md). Until then, leave the provider off and leave all OS settings alone. No device rollback is needed.
