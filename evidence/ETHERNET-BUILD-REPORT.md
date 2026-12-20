# Historical native Ethernet build report

**Superseded architecture.** Read the [corrected Mac-only design](../docs/ETHERNET-CANDIDATE.md). All Ethernet/ARP/ND and TCP/IP termination stay on the Mac and the iPhone remains a stock authenticated socket relay. The earlier synthetic remote-frame findings are preserved as dated observations, not a shipping path or a prerequisite. Their two-peer fixture is no longer part of this candidate.

**Decision: do not install or enable the Ethernet candidate.** The normal Mac app can report the state of its explicit, authenticated relay; it cannot yet route ordinary Mac applications through the iPhone. A compiled Apple provider and an offline byte round trip are two useful prerequisites, not a functioning link.

Tested source: `ef1852231438c9c93f4ed438b382a01909fbad7e` on feature/native-ethernet, based on `8237b9d2cb1429047cb87af52d341bc33b19d182`. The next commit is this report and engineering records only. Tests used temporary workspaces on arm64 macOS 27.0.1 with Xcode 27.2 (27B52), not the detached working checkout or installed app.

## Build and verification ledger

| Check | Result and actual scope |
|---|---|
| Normal Topspot Mac app | Compiled unsigned; universal arm64/x86_64 executable present. The repository's product checker verified the Info.plist, app entry, helper packaging, privacy declaration and notices. No install or launch. |
| Normal iPhone app and widget | Compiled the ordinary app and matching WidgetKit extension unsigned against both the iPhone Simulator SDK (arm64/x86_64 executables) and the iPhoneOS device SDK (arm64 executables). Both product checks passed, including platform, identifiers, versions, privacy manifests, notices and executable presence. No simulator boot or device install/launch. |
| Isolated provider product | Genuine macOS host and embedded `NEEthernetTunnelProvider` system extension compiled unsigned. Real Apple settings constructor had one non-default route and no DNS/proxy. Three start requests were refused before changing settings; three stop callbacks completed. Not registered or activated. |
| Frame transport | 159 offline frame boundary assertions. Across two real Mux/RecordByteStream pairs, a 33-byte datagram and matching 33-byte synthetic reply survived fragmented delivery. Wrong session/generation/peer and oversize cases failed; the shipping iPhone gateway rejected the unnegotiated port without falling back. No phone or cellular endpoint was involved. |
| DNS | 44 offline policy, codec, lease and adapter checks. The disabled-by-default Mac entry requires an authenticated mux, explicit permitted suffixes, current scoped policy and an owned proxy. No actual wire DoH response, system lookup, leak or general UDP behavior was measured. |
| Status and ownership | Five session-gate tests, 484 relay-only presentation cases, 176 session/mux cases, 484 legacy-comparison presentation cases, and executable orchestration. A relay-ready status no longer promises system internet. |
| Coexistence and validation | 66 baseline fixture assertions; four synthetic before/after comparisons; seven acceptance-checker tests. The checker can detect incomplete or inconsistent records, not authenticate a human's observations. No actual live VPN, interface, capture or topology snapshot was used. |

An independent reviewer repeated the frame/mux, DNS, session, menu, provider and validation suites from a clean archive of the tested commit. These are local checks, not GitHub CI or a physical-device acceptance.

### Reproduce without changing networking

From the tested commit on a Mac with Xcode and XcodeGen:

- `python3 tools/apple-smoke.py --device-sdk` compiles the unsigned ordinary products and validates their bundles. The integration run used the same schemes, product checks, no-signing settings and cached dependencies with one build job.
- `sh Spikes/EthernetProvider/check.sh` builds and checks the separate provider; `swift test -j 1 --package-path Spikes/EthernetCandidate` checks the coordinator.
- In the historical tree only, the discarded raw-frame fixture exercised the first proposed boundary. The maintained `sh tools/tests/ethernet-dns/check.sh` and `sh tools/tests/topspot-macos/native-menu/test.sh` exercise the confined resolver and presentation paths without physical validation.
- `python3 -B tools/test-native-coexistence.py`, `python3 -B tools/tests/test_mac_network_comparison.py` and `python3 -B tools/ethernet-acceptance/test_check.py` use synthetic inputs. The separate attended comparator is not needed for these tests.

## What is still missing

1. **Historical hypothesis, not the next action.** Earlier experiments considered a remote packet endpoint, which was not present. The approved replacement keeps the iPhone unchanged and requires a documented Mac ingress, actual Mac-local frame termination and attributed ordinary socket relaying.
2. **The current Mac app cannot activate the candidate.** The installed 0.1.0 (1) bundle examined had neither the necessary effective entitlements nor an embedded extension. A new appropriately signed and provisioned test build, including verified host/provider identities, is required. A managed interface's Settings label alone proves nothing.
3. **Only then is a physical trial meaningful.** With separate approval, a recovery path and both devices attended, verify a single isolated destination before considering any default route. Next measure fresh ordinary system DNS and an ordinary-app HTTPS challenge tied to the phone's cellular session; separately test UDP, scoped/Tailscale traffic, repeated failure and teardown. Never substitute an explicit-proxy fetch or DNS-over-HTTPS fixture for those tests.
4. **Rollback today is simply not installing the probe.** No routes, DNS, proxy settings or VPN profiles were changed. Before any future test, record the baseline, ensure only one settings owner and an alternate recovery path, and verify actual restoration afterward.

See the [architecture and supported alternatives](../docs/ETHERNET-CANDIDATE.md), [frame-plane limits](../docs/ETHERNET-DATAPLANE.md), and [attended checklist](ETHERNET-ACCEPTANCE.md). Do not merge into main or make the probe a shipping settings owner on the strength of these results.
