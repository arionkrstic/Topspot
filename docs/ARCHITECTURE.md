# Topspot · architecture map

**Mac system routing (D34):** [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md). The standard app is relay-only; the new direct build uses the original Passthrough backend. The iPhone remains an authenticated socket relay. A working normal Mac internet path has not been certified.

One-page orientation, as the code stands on 2026-12-19. **No Topspot app has been compiled on an Apple SDK or run on a device**; only the platform-independent packages build and test, on Linux CI. Status: [README](../README.md#roadmap). Decisions: [DESIGN.md](DESIGN.md) D01–D29 (D23 lists corrections to earlier entries). Claims: [board](../agents/BOARD.md). Paths: [map](../agents/MAP.md).

## What it does

Topspot lets a Mac use the cellular connection of the user's own iPhone without Personal Hotspot.

- **BLE control is mandatory in every mode.** Pairing, authentication, settings and every mode change go over Bluetooth LE, also when data goes over a cable.
- **Peer-to-peer Wi-Fi (target: AWDL) is the default data link.** BLE data is the fallback and the low-demand path. **USB** carries data only when the user picks USB only; plugging in a cable selects nothing.
- **Personal Hotspot is never used**, not as a link, for discovery or as a fallback. Shared infrastructure Wi-Fi never carries the data link.

## The two apps

Defined in `Topspot.yml` (XcodeGen), separate from the inherited Passthrough `project.yml` ([D10](DESIGN.md#d10--separate-topspot-xcode-project--2026-12-19)). Floors: macOS 14.5, iOS 17.5 (set by the inherited package).

| Target | Role | Main files |
|---|---|---|
| `TopspotMac` | Menu bar client: BLE central, peer Wi-Fi listener, USB opener, loopback SOCKS proxy, menu UI, opt-in keep-awake | `Topspot/macOS/`: `TopspotMacApp`, `ClientController`, `LocalProxy`, `USBLink`, `MenuView`, `KeepAwake` |
| `TopspotPhone` | iPhone gateway: BLE peripheral, peer Wi-Fi dialer, USB listener, cellular-only SOCKS server, dashboard, Pocket Mode, diagnostics | `Topspot/iOS/`: `TopspotPhoneApp`, `GatewayController`, `GatewayView`, `PocketModeView`, `DeviceConditions`, `LifecycleTracer`, `GatewayActivity` |
| `TopspotWidgets` | Live Activity and Dynamic Island (status only), embedded in `TopspotPhone` | `Topspot/Widgets/`, `Topspot/Activity/` |

`Topspot/Shared/`: `RecordByteStream` (the inherited `ByteStream` over sealed records), `ResumeBridge` (resume records to and from mux state) and `SessionSupport` (the build's recovery variant, BLE flow trace gate, the single `WakeTimer`, change-only publishing, `LiveValue`). The BLE data session and its sealed backlog are one `BluetoothDataChannel` (TopspotSecurity, [BLE-DATA-CHANNEL.md](BLE-DATA-CHANNEL.md)). Permissions, entitlements and privacy manifests: [APPSTORE.md](APPSTORE.md).

## Packages and targets

**`Packages/TopspotCore`** (Topspot's own code):

| Target | Contents | Builds on |
|---|---|---|
| `TopspotCore` | Foundation only, no I/O. `SessionMachine` (Mac) and `GatewayMachine` (iPhone), `SessionDriver` and `GatewayDriver` ([GATEWAY-DRIVER.md](GATEWAY-DRIVER.md)), control messages and codec, transport modes and resolver, Auto policy, `TransportCoordinator`, `DemandMeter`, `GatewayDemand`, BLE framing and flow control, `PeerCandidates`, `PathClassifier`, `ResumeRecord`, trace recorder, analysis and report, `RecoveryExperiment`, `RecoverySettings`, `Heartbeat`, `RouteJournal`, `KeepAwakePolicy`, `ActivityThrottle`, status wording | Linux CI and Apple |
| `TopspotSecurity` | Noise KK, pairing, encrypted control, data-link binding and sealed records, `SecureStreamSession`, pairing window and ledger, device store (in memory and Keychain) | Linux CI (swift-crypto); `KeychainDeviceStore` Apple only, uncompiled |
| `TopspotBluetooth` | CoreBluetooth `BLELinkCore`, `ControlCentral` (Mac), `ControlPeripheral` (iPhone), GATT UUIDs | Apple only (`canImport`), uncompiled |
| `TopspotNetwork` | `PeerWiFiLink.swift`: `TopspotBonjour` parameters, `SecureConnection`, `PeerWiFiListener`, `PeerWiFiDialer`, `USBDataListener` | Apple only (`canImport`), uncompiled |
| `topspot-trace` | Report for W2 trial traces ([tools.md](../evidence/tools.md)) | Logic (`TraceReport`) tested in CI; the command has not run on real traces |
| `topspot-bench` | Data-path benchmark ([EFFICIENCY.md](EFFICIENCY.md#measurements); first Apple build risks in [BUILD-RISKS.md](BUILD-RISKS.md)) | Built in CI, run there as a smoke test |

`tools/`: `bench-ab.sh` and `bench-compare.py` compare two commits' benchmarks on one machine (P2.6); `noise-ref/` is an independent Python Noise KK reference for the test vectors.

**`Packages/PassthroughCore`** (inherited, Apache-2.0): the apps link only its `PassthroughCore` product, for `ByteStream`, `Mux`, `Splice` and `SOCKS5Server`. `TopspotMac` also compiles the inherited `PhoneTransport/USBMuxClient.swift` as a source file. No iroh, VPN, shell, screen, clipboard or hotspot code is linked, though Xcode still resolves iroh-ffi because the inherited manifest declares it ([UPSTREAM.md](UPSTREAM.md), A1). Modified upstream files: `SOCKS5.swift` (`listens`, `strictCellular`, `logsDestinations`, `localDNSFallback`) and `DNSRedirect.swift` ([SOCKS-PRIVACY.md](SOCKS-PRIVACY.md)).

## Control plane: BLE, pairing, Noise KK

- **GATT** ([D04](DESIGN.md#d04--radio-and-execution-boundaries), [D27](DESIGN.md#d27--ble-radio-use--2026-12-19)): one Topspot service with a control and a data characteristic, notifications and writes without response on both, fragments sized to the write length after the MTU exchange. `BLEFraming` fragments and reassembles with bounds; `BLEFlow` gives control priority and paces data with byte credits ([D12](DESIGN.md#d12--ble-flow-control--2026-12-19)), sealed inside the control session ([D21](DESIGN.md#d21--sealed-ble-credit--2026-12-19)). The Mac is always the central.
- **Pairing** ([D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19)): user-opened window on the iPhone, commit–offer–reveal, a six-digit code both users confirm, then HMAC confirmations; only then is the peer's Curve25519 key stored. Failures and lockouts persist in `PairingLedger`. Small-order keys are refused everywhere.
- **Session**: every connection runs `Noise_KK_25519_ChaChaPoly_SHA256` (prologue `topspot-v1`) over BLE control with both stored keys. The gateway treats the Mac as authenticated only when its first sealed message opens ([D17](DESIGN.md#d17--gateway-client-ownership--2026-12-19)). Control messages are `[version][JSON]`, at most 4096 bytes: capabilities, settings, mode proposal and decision, gateway status, goodbye, and the optional gateway demand report and ping/pong ([D18](DESIGN.md#d18--gateway-demand-and-control-round-trips--2026-12-19)).
- **Rules** ([D03](DESIGN.md#d03--auto-policy-initial-hypotheses-only), [D07](DESIGN.md#d07--platform-independent-control-core--2026-12-19), [D19](DESIGN.md#d19--grace-and-recovery-run-until-re-authentication--2026-12-19)): no data path without control, authentication and the gateway's acceptance. On control loss nothing new starts; a flowing path may continue for a 30 s grace, then closes. Recovery is bounded (1–30 s, 6 attempts) and resets only on re-authentication. Revoking a device ends its live session.
- **Deadlines**, all clamped hypotheses to calibrate in W2: control connect 30 s ([D29](DESIGN.md#d29--control-connection-deadline--2026-12-19)); authentication and proposal answer 10 s each ([D25](DESIGN.md#d25--control-plane-deadlines--2026-12-19)); data-path setup 20 s for peer Wi-Fi and USB, 15 s for BLE ([D24](DESIGN.md#d24--data-path-setup-deadlines--2026-12-19)). Each machine asks for one wake per event ([D26](DESIGN.md#d26--one-wake-per-event-and-idle-sampling--2026-12-19); [EFFICIENCY.md](EFFICIENCY.md)).

## Data plane

```
Mac app ──SOCKS5──▶ LocalProxy 127.0.0.1:17890 ──▶ Mux (one stream per connection)
   ──▶ RecordByteStream ──▶ sealed records on the active data link (peer Wi-Fi | BLE | USB)
   ──▶ iPhone Mux ──▶ SOCKS5Server (no listener, strictCellular) ──▶ cellular ──▶ Internet
```

- **Binding** ([D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19), [D20](DESIGN.md#d20--data-link-key-confirmation--2026-12-19)): each data link runs its own Noise KK handshake with prologue `topspot-data-v2`, the control session hash and the agreed transport, so it works only for this session, this pair of devices and the transport the gateway armed. The Mac then sends a sealed key confirmation; the iPhone counts the link ready only when it opens. Stream links carry `[length:2][sealed record]`.
- **Peer Wi-Fi** ([LINKS.md](LINKS.md)): the Mac publishes `_topspot._tcp` with a session-derived tag and listens; the iPhone dials every matching advertisement (`PeerCandidates`) pinned to the peer interface. `PathClassifier` refuses any connection not on `awdl*`/`llw*` or that uses the Personal Hotspot address range.
- **BLE data**: the same `SecureStreamSession` over the data characteristic, under the flow controller.
- **USB** ([USB.md](USB.md)): the Mac watches usbmuxd for exactly one iPhone and, only under USB only, connects to the iPhone's loopback listener on port 7893. The cable gets no trust. Detach under USB only goes offline, never to another link.
- **iPhone egress**: mux streams for port 7890 go to the inherited `SOCKS5Server` with `listens = false` (nothing else on the phone can reach it) and `strictCellular = true` (no Wi-Fi fallback).

## Transports and policy

Modes (`DataMode`): **Auto** (peer Wi-Fi first, BLE fallback; never USB), **Bluetooth only**, **Peer-to-peer Wi-Fi only**, **USB only**. Manual modes constrain data, never control, and are never overridden. In Auto, `TransportCoordinator` ([D13](DESIGN.md#d13--transport-coordinator--2026-12-19)) feeds demand to `TransportPolicy` and turns a promotion or demotion into a proposal over BLE control; `SessionMachine` does make-before-break and closes the old path after the gateway accepts. Thresholds (up: 30 KB/s for 3 s, a 64 KiB backlog or 500 ms interactive delay; down: under 10 KB/s for 60 s; 1–60 s backoff) are untuned hypotheses.

## Resume across links

Both ends run a resumable inherited `Mux` named after the control session. When a different link becomes active, the iPhone sends its stream positions as the first record after the key confirmation, the Mac answers with its own, and each side resends only unconfirmed bytes ([D02](DESIGN.md#d02--sessions-outlive-individual-links-not-dead-sockets), [D09](DESIGN.md#d09--session-continuity-reuses-the-inherited-mux--2026-12-19), [D11](DESIGN.md#d11--resume-protocol-across-links--2026-12-19)). A suspended mux ends after 120 s; UDP is not retained. A mux belongs to one Mac. Wired in source, unproven.

## Demand measurement

`DemandMeter` ([D16](DESIGN.md#d16--demand-measurement--2026-12-19)) turns the Mac proxy's offered bytes and the BLE queue into samples (1 s while busy, 4 s when idle, D26); it never uses link throughput. The gateway adds bytes queued toward the Mac and bytes from the Internet, and the Mac times BLE control round trips with pings ([D18](DESIGN.md#d18--gateway-demand-and-control-round-trips--2026-12-19)).

## Tracing and evidence

`TraceRecorder` keeps typed, redacted events (no addresses, names, identifiers or payloads) with monotonic times on both ends; the user exports them with Copy diagnostics (Mac) or Share diagnostics (iPhone). `LifecycleTracer` only observes app and lock notifications. `TraceAnalysis`, `RecoveryExperiment` and `topspot-trace` align two traces and report outages and the first failing layer ([D14](DESIGN.md#d14--locked-screen-evidence--2026-12-19)). Recovery variants: [RECOVERY.md](RECOVERY.md) ([D22](DESIGN.md#d22--recovery-variant-switches--2026-12-19)). Trial rules: [evidence/README.md](../evidence/README.md); procedures [W1](../evidence/W1-first-demo-procedure.md), [W2](../evidence/W2-lock-trial-procedure.md).

## Status surfaces and safety

- Mac menu: status from `StatusPresentation` (Bluetooth control is never shown as Internet), mode picker, rates and bytes, pairing, keep-awake (idle-sleep assertion only, released on low battery or heat) ([D06](DESIGN.md#d06--small-native-ui)).
- iPhone: Start/Stop, paired Macs and removal, link and cellular state, heat and battery warnings, Pocket Mode (explicit, unlocked, restored on exit), Live Activity throttled by `ActivityThrottle`. Stop ends every link, the SOCKS server and the activity.
- System routing is design only: [ROUTING.md](ROUTING.md) and `RouteJournal` ([D15](DESIGN.md#d15--system-routing-ownership--2026-12-19)). No privileged helper is built or authorized; the Mac changes no system network state.
- Threat model and open gaps: [SECURITY.md](SECURITY.md) ([D05](DESIGN.md#d05--security-and-network-ownership)).

## What is compiled where

| Code | Linux CI (`.github/workflows/topspot-core.yml`, `swift test --package-path Packages/TopspotCore`) | Apple SDK |
|---|---|---|
| `TopspotCore`, `TopspotSecurity` (except Keychain), their tests, `TraceReport`; `topspot-bench` run once as a smoke test | Compiled and tested ([CI record](../evidence/B1-D1-logic-ci.md)) | Not yet built |
| `TopspotBluetooth`, `TopspotNetwork`, `KeychainDeviceStore` | Compiled empty (`canImport`) | Never compiled |
| `Topspot/**` apps and widget, `Topspot.yml` | Outside CI | Never generated or compiled |
| Inherited `PassthroughCore` (`Mux`, `SOCKS5`, usbmuxd client) | Outside CI | Not built by Topspot yet |

The Linux tests are logic tests with fake clocks and simulated transports; they prove nothing about radios, AWDL, usbmuxd, lifecycle, energy or locked behavior. Next step is a first build on a Mac ([APPSTORE.md](APPSTORE.md#first-build-on-a-mac--checklist), then the W1 procedure).
