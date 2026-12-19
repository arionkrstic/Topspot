# Passthrough · initial source review

`baseline/passthrough` = `c5096aef10e6503a26e3ed9f977a47b51f412022`. All source observations below refer to this tree, not device results.[1] Compare using `git diff baseline/passthrough...main`. Do not advance the baseline branch. The fork replaces the upstream README and removes inherited CI, publishing, funding and ownership metadata on main; the originals remain in the baseline.

## First findings

The upstream guide, `docs/GUIDE.md:123`, reports a lock-related peer Wi-Fi outage of a minute or longer and defaults to hotspot. Commit `65f4d70` documents the early probe, connection direction and resumable link. The upstream README describes the hotspot-based iPad path. Searches of upstream issues for `AWDL` and `locked` returned no matches in this pass, not proof of absence.[1] **Not reproduced locally.** Inspect the timeline with both ends instrumented before blaming the radio.

Apple TN3120 excludes using a packet tunnel provider to host a listener or proxy server.[2] Treat the inherited extension host as a comparison subject, not a supported Topspot relay backend. Start with `InProcessHost`. A successful entitlement, install or overnight run does not resolve a use-case conflict. A future real packet tunnel client needs its own review.

Peer-to-peer opt-in allows peer interfaces; it does not identify the actual route.[3] CoreBluetooth background modes allow particular events, with limits on discovery, execution and restoration.[4] A callback is not proof of sustained forwarding. Gate all locked claims on documented purpose and repeatable hardware results.

## Source map at the pin

`C/` means `Packages/PassthroughCore/Sources/PassthroughCore/`; `T/` means `Packages/PassthroughCore/Sources/PhoneTransport/`.[1]

| Area | File and symbol | Review before reuse |
|---|---|---|
| Transport | `T/PhoneDevice.swift` → `PhoneLink`, `USBMuxLink`; `T/USBMuxClient.swift` → `USBMux`; `T/DeviceWatcher.swift` → `USBMuxWatcher` | Cable trust, authentication, readiness and detach. |
| Wireless | `T/WirelessListener.swift` → `WirelessListener`, `MuxLink`; `T/WirelessWatcher.swift` → `WirelessWatcher`; `C/WirelessLink.swift` → `WirelessLink`, `WirelessDialer`, TLS options and resume | Separate peer discovery from hotspot; inspect identity binding. |
| Framing | `C/Mux.swift` → `MuxFrame`, `MuxStreamState`, `Mux.resume`, `MuxStream` | Existing resumability is not proof of BLE or cable migration. |
| Egress | `C/PassthroughService.swift` → `PassthroughService`; `C/SOCKS5.swift` → `SOCKS5Server`, cellular parameter near line 468 | Verify every route including DNS and UDP. |
| Hosting | `iOS/App/ProxyHost.swift` → `ExtensionHost`, `InProcessHost`; `iOS/Tunnel/PacketTunnelProvider.swift` → `PacketTunnelProvider.startHotspot` | Separate phone hosting and iPad client roles. |
| iPad | `C/IPadEnrollment.swift` → `IPadEnrollment`; `C/UpstreamPhone.swift` → `HotspotTunnel`; `T/HotspotClient.swift` | Replace hotspot assumptions; review `Spikes/LinkProbe/README.md` as history. |
| Mac | `macOS/App/Session/SessionCoordinator.swift` → `SessionCoordinator`; `macOS/App/Views/MenuBarIcon.swift` → `MenuBarIcon`; `macOS/App/Power/KeepAwake.swift` → `KeepAwakeController` | Retain minimal controls and verify opt-in and safety releases. |
| Routing | `macOS/Helper/TunnelEngine.swift` → `TunnelEngine`; `macOS/Helper/HotspotGuard.swift` → `HotspotGuard`; `macOS/Helper/PacketFilter.swift` | Distinguish protection from dependency. Do not delete guards by name. |

## Dependency gate — before prototypes

Root `LICENSE` is Apache-2.0; preserve `NOTICE`, attribution, notices for modified files and all component terms. `THIRD_PARTY_NOTICES.md` and `Vendor/HevSocks5Tunnel/LICENSES.md` list MIT for hev-socks5-tunnel, hev-task-system and libyaml and BSD-3-Clause for lwIP. FreeRDP/WinPR and OpenSSL are listed as Apache-2.0. `Packages/PassthroughCore/Package.swift` pins iroh-ffi 1.1.0. `Vendor/VPNEngines/bin/openvpn` is listed as GPL-2.0 with a linking exception.[1] This is an initial inventory, not clearance.

**Block OpenVPN from Topspot targets, scripts, tests and fallbacks.** Inherited binaries still exist in this source tree. Isolate them before building. Exclude unrelated remote desktop, remote shell, VPN and cloud dependencies, including WireGuard and iroh, from the minimal graph. Prefer reviewed native APIs or original and permissively licensed adapters. No GPL-family or copyleft-only application components, direct, transitive or optional. Do not import personal project code. Verify exact revisions, checksums, provenance, assets, selected dual-license terms, build scripts, linked artifacts, SDK and redistribution conditions before approval. Unknowns block use. Retain notices even for unused inherited material.

## Baseline test report · 2026-12-18

Source and history inspected on Linux. `xcodebuild` unavailable. No Apple build, provisioning, runtime, energy or lock tests performed. On an authorized Mac, after the dependency gate, inspect `project.yml`, local signing configuration and the pinned `.github/workflows/ci.yml` on the baseline branch. Use a separate checkout. Record `xcodebuild -version`, `swift --version`, `xcodegen --version`, then `swift test --package-path Packages/PassthroughCore`, `xcodegen generate` and `xcodebuild -list -project Passthrough.xcodeproj` where approved. Compare `PassthroughMac` and `Passthrough` schemes with the pinned build prerequisites. Record exact destinations, commands and failures, never commit signing material. Do not run a privileged installer as a build check.

Further checks: [capability matrix](https://developer.apple.com/help/account/reference/supported-capabilities-ios/), [interface constraints](https://developer.apple.com/documentation/network/nwparameters/requiredinterfacetype), [Network.framework migration](https://developer.apple.com/documentation/technotes/tn3213-moving-from-multipeer-connectivity-to-network-framework), [ActivityKit](https://developer.apple.com/documentation/activitykit), [Wi-Fi Aware](https://developer.apple.com/documentation/wifiaware).

## Sources

[1] https://github.com/Dweej-Patel/passthrough/tree/c5096aef10e6503a26e3ed9f977a47b51f412022
[2] https://developer.apple.com/documentation/Technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers
[3] https://developer.apple.com/documentation/network/nwparameters/includepeertopeer.md
[4] https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html
