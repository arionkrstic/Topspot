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

## A1.1 · Minimal target graph · 2026-12-19

Source inspection of `013f191` on Linux. Nothing compiled. Paths are relative to the repository root; `PC/` is `Packages/PassthroughCore/Sources/`.

**Packages a Topspot build needs:** `PassthroughCore`, `PhoneTransport`, `PassthroughUI` and `HelperLogic`. None of them links iroh, FreeRDP, `ShellHost` or `ScreenHost`. `PassthroughCore` imports Foundation, Network, CryptoKit, Security, os, notify, Darwin and AVFoundation (`MacSound.swift` only). It still carries shell, screen and push wire code plus `irohID` string fields, so it needs trimming, not replacement. New Topspot logic lives in `Packages/TopspotCore` (Foundation only) so it can be tested without the inherited graph.

**Coupling that blocks a minimal build:**
- `Package.swift:34-38` declares iroh-ffi 1.1.0 for the whole package, so any consumer resolves it. The deployment floors iOS 17.5 / macOS 14.5 come from iroh.
- `project.yml:345-354` copies `Vendor/VPNEngines/bin/openvpn` (GPLv2, `Vendor/VPNEngines/licenses/OPENVPN-COPYING`) and `wireguard-go` into the Mac app. **Must be removed from any Topspot target.**
- The iOS app (`project.yml:36-112`) links IrohTransport, ScreenClient, RemoteDesktop and SwiftTerm and embeds the tunnel, widget and notification extensions. The Mac app links VPNConfig, ShellHost, ScreenHost, ClipSync, ScreenEngine, IrohTransport and SwiftTerm and embeds the screen engine, terminal and microphone driver.
- `macOS/App/Session/SessionCoordinator.swift:7` imports `ShellHost`; it also owns `vpnLayer`, the ADB watcher and `syncHotspotGuard`. `iOS/App/AppModel.swift:29-32` owns `ShellModel` and `HotspotModel`.
- `Config/Identity.xcconfig` sets `PASSTHROUGH_ID = dev.dpatel.passthrough`; every bundle ID, App Group and keychain group derives from it.

| Component | Class | Reason |
|---|---|---|
| `ByteStream`, `Mux`, `Splice`, `SOCKS5Server`, `ControlAuth`, `PairingRegistry`, `KeychainSecrets`, `HandshakeLimiter`, `CResolv` | Required, reusable | Transport-agnostic relay pieces; verify on Apple toolchain. |
| `PassthroughService`, `ControlServer`, `WirelessLink`/`WirelessDialer`, `WirelessListener`, `USBMux*`, `ControlClient`, `MacIdentity` | Required, needs adaptation | Remove hotspot branches, iroh fields and shell service; bind to BLE control. |
| `InProcessHost`, `SessionCoordinator`, `HelperClient`, `PassthroughHelper` + HevSocks5Tunnel (MIT/BSD-3) | Required, needs adaptation | Strip VPN, shell, ADB and screen features. |
| `HotspotGuard` (Mac helper) | Awaiting review | Rejects routes through a hotspot; may be protective. Do not delete by name. |
| `PassthroughUI` | Required, reusable | SwiftUI only. |
| `ExtensionHost`, `PacketTunnelProvider` | Incompatible as relay host | Dummy tunnel hosting a listener; see TN3120. |
| IrohTransport, ShellHost, CPTY, SwiftTerm, PassthroughTerm, ScreenHost/Client/Engine, CVirtualDisplay, CZlib, ClipSync, RemoteDesktop, FreeRDP, microphone driver, VPNConfig, KillSwitch, VPN runners, ADB, `HotspotClient`, `HotspotModel`, `HotspotRole`, `IPadEnrollment` | Unrelated or incompatible | Excluded features, GPL binary or Personal Hotspot dependency. |
| Widgets, notifications extension, `MacActivityController` | Unrelated for now | Revisit in I1 with Topspot-specific state. |

**No CoreBluetooth code, Bluetooth usage strings or `UIBackgroundModes` exist anywhere.** BLE control is new work.

Next for N1: add Topspot app targets that link only the four packages above, without copy phases for `Vendor/VPNEngines`, and gate excluded features out of the shared coordinators rather than deleting upstream files.

**What the Topspot apps actually take (later on 2026-12-19, N1 and [D10](DESIGN.md#d10--separate-topspot-xcode-project--2026-12-19)).** The Topspot apps are a separate project (`Topspot.yml`) rather than adapted inherited coordinators. `TopspotMac` and `TopspotPhone` link only the `PassthroughCore` product from this package (for `ByteStream`, `Mux`, `Splice` and `SOCKS5Server`); `TopspotMac` also compiles one file, `PhoneTransport/USBMuxClient.swift`, as its own source ([USB.md](USB.md)). `PhoneTransport`, `PassthroughUI`, `HelperLogic`, `SessionCoordinator`, `InProcessHost` and the helper are not linked, no `Vendor/VPNEngines` copy phase exists, and Xcode resolves but links no iroh-ffi. Splitting the manifest so iroh-ffi is not even resolved remains open. Nothing has been compiled on an Apple SDK yet.

## L1.1 · Platform use at the pin · 2026-12-19

Source inspection only. On the wireless link the Mac listens (`PC/PhoneTransport/WirelessListener.swift:57-82`, TLS 1.3 server, Bonjour `_passthrough._tcp`) and the phone dials (`PC/PassthroughCore/WirelessLink.swift:321-339`, TLS pinned to the Mac certificate's SHA-256). `includePeerToPeer` follows a setting that is **off by default**; no `requiredInterfaceType` is set on the link. The carrier is only read after the fact from `currentPath.availableInterfaces` names (`awdl`/`llw`, `anpi`, `bridge`/`ap`, `WirelessLink.swift:54-87`). Egress sets `requiredInterfaceType = .cellular` only when `cellularOnly` is on (`SOCKS5.swift:455-476`, off by default) and falls back to any interface after 10 s of cellular loss, which Topspot must not do silently.

Trust is HMAC proof of a code-paired token (`Pairing.swift:314-401`, `ControlAuth.swift`); the wireless link key is handed over only on an authenticated USB control session. USB attachment alone grants nothing. Topspot moves this hand-over to BLE.

The phone host has two forms. `InProcessHost` (`iOS/App/ProxyHost.swift:62-109`) runs the service in the foreground app with the idle timer disabled and no background task, audio or location tricks. `ExtensionHost` runs the service inside a packet tunnel with a single unreachable /32 route (`iOS/Tunnel/PacketTunnelProvider.swift:37-64`), which TN3120 excludes. **Decision: Topspot's supported first path is `InProcessHost` in the foreground.** Background and locked hosting is unresolved until W2.

| Capability | Inherited use | Topspot status |
|---|---|---|
| Network.framework peer-to-peer | Optional, off by default | Required on; actual AWDL path needs a device. |
| CoreBluetooth central (Mac) / peripheral (phone) | None | New. Written since (`TopspotBluetooth`, GATT only, uncompiled); usage strings, the `bluetooth-peripheral` mode and a restoration identifier are in `Topspot.yml` and the app ([APPSTORE.md](APPSTORE.md)). Background behavior and an L2CAP comparison still need hardware. |
| Network Extension packet tunnel | Dummy tunnel host | Not used as a relay host. |
| App Groups, keychain sharing | `group.$(ID)`, `.widget`, `.push` | Needed only if an extension shares state; Personal Team limits unverified. |
| ActivityKit / WidgetKit | Mac keep-awake status | Rebuild for gateway status in I1; not an execution mechanism. |
| Cellular-required egress | Optional | Required in Topspot; verify while the phone is also on Wi-Fi. |

## Dependency decisions · Topspot packages

| Dependency | Version | License | Used by | Decision |
|---|---|---|---|---|
| [apple/swift-crypto](https://github.com/apple/swift-crypto) | exactly `3.15.1` (swift-asn1 1.8.1), as resolved by CI on 2026-12-19 | Apache-2.0 | `TopspotSecurity` | Approved by the maintainer 2026-12-19. On Apple platforms it re-exports CryptoKit; on Linux it builds BoringSSL (ISC/OpenSSL-style permissive terms) for tests only. Pulls swift-asn1 (Apache-2.0). |

Test-only tool outside the repository: Python `noiseprotocol` 0.3.1 (MIT) generated Noise vectors once; it is not a project dependency.

## Modified upstream files

| File | Change | Date |
|---|---|---|
| `Packages/PassthroughCore/Sources/PassthroughCore/SOCKS5.swift` | Added `Configuration.listens` (skip the loopback listener) and `Configuration.strictCellular` (require cellular for every outbound socket). For strict TCP and UDP, prefer the first cellular interface on the satisfied cellular monitor path, otherwise require the cellular type. Stop and path loss clear the selection. This allows the OS to translate numeric IPv4 endpoints on the observed IPv6-only cellular path without enabling Wi-Fi fallback. Added `Configuration.logsDestinations` (keep destinations, ports and the DNS server out of every log line) and `Configuration.localDNSFallback` (`.deviceResolverOnly`: never the public fallback resolver; refuse a local DNS query cleanly when the phone has no resolver). Defaults preserve Passthrough behavior. Marked in the file header and at each change. See [SOCKS-PRIVACY.md](SOCKS-PRIVACY.md). Route strict device-only local DNS through `CellularDNS.swift` for UDP and TCP. Bound pending work and stop queries on interface retirement. | 2026-12-19, 2026-12-20, 2026-12-21 |
| `Packages/PassthroughCore/Sources/PassthroughCore/Splice.swift` | Treat an unsuccessful final write as a stream error; do not retain the negotiated relay waiting for EOF in the other direction. Successful half-close behavior is unchanged. | 2026-12-20 |
| `Packages/PassthroughCore/Sources/PassthroughCore/DNSRedirect.swift` | Added `deviceServer(from:)` (the phone's resolver or nil) and `refusal(for:)` (a DNS REFUSED answer). `server(from:)` result unchanged. Marked in the file header. Share single-question and EDNS bounds checks with the new cellular adapter. | 2026-12-19, 2026-12-21 |

- Topspot changes to inherited `Packages/PassthroughCore/Sources/PassthroughCore/Mux.swift`: invalidate queued read callbacks when their transport is detached, allow opt-in in-memory stream correlation in controlled fixtures, and ignore late WINDOW credit for removed streams instead of resetting a peer that is still draining an upload. Unknown DATA and FIN still receive RESET. No wire-format or cryptographic changes.

## R1.1 restore: modified upstream files (2026-12-20)

- `macOS/Helper/TunnelEngine.swift`: same upstream source selected by both projects; compile-time scoped integration for Topspot's owned service, staging, interface and cleanup. Not byte-identical to the original.
- `macOS/Helper/EngineProcess.swift`: original Hev child protocol, additional Topspot lifecycle and child-environment restrictions.
- `macOS/Helper/Shell.swift` → `macOS/Helper/StagedEngines.swift`: shared signed-executable staging extracted; the direct build uses its own checked directory and does not link the upstream command/recovery service.
- `Vendor/HevSocks5Tunnel` remains unchanged; see its included licenses and the existing NOTICE / third-party notices. No Ethernet code or substitute network stack imported. [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md).
