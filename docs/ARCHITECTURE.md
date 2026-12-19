# Topspot · architecture map

A one-page orientation for a new engineer. It describes the code as it stands on 2026-12-19. **No Topspot app has been compiled on an Apple SDK or run on a device yet**; only the platform-independent packages build and test, on Linux CI. Status per milestone lives in the [README](../README.md#roadmap), decisions in [DESIGN.md](DESIGN.md) (D01–D20), current claims on the [board](../agents/BOARD.md).

## What it does

Topspot lets a Mac use the cellular connection of the user's own iPhone without Personal Hotspot.

- **BLE control is mandatory in every mode.** Pairing, authentication, settings and every mode change go over Bluetooth LE, also when data goes over a cable.
- **Peer-to-peer Wi-Fi (target: AWDL) is the default data link.** BLE data is the fallback and the low-demand path. **USB** carries data only when the user picks USB only; plugging in a cable selects nothing.
- **Personal Hotspot is never used**, not as a link, for discovery or as a fallback. Shared infrastructure Wi-Fi never carries the data link.

## The two apps

Defined in `Topspot.yml` (XcodeGen), separate from the inherited Passthrough `project.yml` ([D10](DESIGN.md#d10--separate-topspot-xcode-project--2026-12-19)). Floors: macOS 14.5, iOS 17.5 (set by the inherited package).

| Target | Role | Main files |
|---|---|---|
| `TopspotMac` | Menu bar client: BLE central, peer Wi-Fi listener, USB opener, loopback SOCKS proxy, menu UI, opt-in keep-awake | `Topspot/macOS/ClientController.swift`, `LocalProxy.swift`, `USBLink.swift`, `MenuView.swift`, `KeepAwake.swift` |
| `TopspotPhone` | iPhone gateway: BLE peripheral, peer Wi-Fi dialer, USB listener, cellular-only SOCKS server, dashboard, Pocket Mode, diagnostics | `Topspot/iOS/GatewayController.swift`, `GatewayView.swift`, `PocketModeView.swift`, `LifecycleTracer.swift`, `GatewayActivity.swift` |
| `TopspotWidgets` | Live Activity and Dynamic Island (status only), embedded in `TopspotPhone` | `Topspot/Widgets/`, `Topspot/Activity/` |

`Topspot/Shared/` holds `RecordByteStream` (the inherited `ByteStream` over sealed records) and `ResumeBridge` (resume records to and from mux state). Permissions, entitlements and privacy manifests: [APPSTORE.md](APPSTORE.md).

## Packages and targets

**`Packages/TopspotCore`** (new, Topspot's own code):

| Target | Contents | Builds on |
|---|---|---|
| `TopspotCore` | Foundation only, no I/O. Session machines (`SessionMachine` on the Mac, `GatewayMachine` on the iPhone), `SessionDriver`, control messages and codec, transport modes and resolver, Auto policy, `TransportCoordinator`, `DemandMeter`, `GatewayDemand`, BLE framing and flow control, `PeerCandidates`, `PathClassifier`, `ResumeRecord`, trace recorder and analysis, `RecoveryExperiment`, `RouteJournal`, `KeepAwakePolicy`, `ActivityThrottle`, status wording | Linux CI and Apple |
| `TopspotSecurity` | Noise KK, pairing, encrypted control, data-link binding and sealed records, `SecureStreamSession`, pairing window and ledger, device store (in memory and Keychain) | Linux CI (swift-crypto); `KeychainDeviceStore` Apple only, uncompiled |
| `TopspotBluetooth` | CoreBluetooth `ControlCentral` (Mac) and `ControlPeripheral` (iPhone), GATT UUIDs | Apple only (`canImport`), uncompiled |
| `TopspotNetwork` | Network.framework `PeerWiFiListener`, `PeerWiFiDialer`, `USBDataListener`, `SecureConnection`, `TopspotBonjour` parameters | Apple only (`canImport`), uncompiled |
| `topspot-trace` | Command-line report for W2 trial traces ([tools.md](../evidence/tools.md)) | Meant for the Mac or Linux; its logic (`TraceReport`) is tested in CI, the command has not been run on real traces |

**`Packages/PassthroughCore`** (inherited, Apache-2.0): the apps link only its `PassthroughCore` product, for `ByteStream`, `Mux`, `Splice` and `SOCKS5Server`. `TopspotMac` also compiles the inherited `PhoneTransport/USBMuxClient.swift` as a source file. No iroh, VPN, shell, screen, clipboard or hotspot code is linked, though Xcode still resolves iroh-ffi because the inherited manifest declares it ([UPSTREAM.md](UPSTREAM.md), A1). The only modified upstream file is `SOCKS5.swift` (`listens`, `strictCellular`).

## Control plane: BLE, pairing, Noise KK

- **GATT** ([D04](DESIGN.md#d04--radio-and-execution-boundaries)): one Topspot service with a control characteristic and a data characteristic, notifications on both, fragments sized to `maximumWriteValueLength`. `BLEFraming` fragments and reassembles with bounds; `BLEFlow` gives control priority and paces data with byte credits ([D12](DESIGN.md#d12--ble-flow-control--2026-12-19)). The Mac is always the central.
- **Pairing** ([D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19)): user-opened window on the iPhone, commit–offer–reveal, a six-digit code both users confirm, then HMAC confirmations; only then is the peer's Curve25519 key stored. Failures and lockouts persist in `PairingLedger` (escalating up to 24 h). Small-order keys are refused everywhere.
- **Session**: every connection runs `Noise_KK_25519_ChaChaPoly_SHA256` (prologue `topspot-v1`) over BLE control with both stored keys. The gateway treats the Mac as authenticated only when its first sealed message opens ([D17](DESIGN.md#d17--gateway-client-ownership--2026-12-19)). Control messages are `[version][JSON]`, at most 4096 bytes: capabilities, settings, mode proposal and decision, gateway status, goodbye, and the optional gateway demand report and ping/pong ([D18](DESIGN.md#d18--gateway-demand-and-control-round-trips--2026-12-19)).
- **Rules** ([D03](DESIGN.md#d03--auto-policy-initial-hypotheses-only), [D07](DESIGN.md#d07--platform-independent-control-core--2026-12-19), [D19](DESIGN.md#d19--grace-and-recovery-run-until-re-authentication--2026-12-19)): no data path without control, authentication and the gateway's acceptance. On control loss nothing new starts; a flowing path may continue for a 30 s grace, then closes. Recovery is bounded and resets only on re-authentication. Revoking a device ends its live session.

## Data plane

```
Mac app ──SOCKS5──▶ LocalProxy 127.0.0.1:17890 ──▶ Mux (one stream per connection)
   ──▶ RecordByteStream ──▶ sealed records on the active data link (peer Wi-Fi | BLE | USB)
   ──▶ iPhone Mux ──▶ SOCKS5Server (no listener, strictCellular) ──▶ cellular ──▶ Internet
```

- **Binding** ([D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19), [D20](DESIGN.md#d20--data-link-key-confirmation--2026-12-19)): each data link runs its own Noise KK handshake with prologue `topspot-data-v2`, the control session hash and the agreed transport, so it works only for this session, this pair of devices and the transport the gateway armed. The Mac then sends a sealed key confirmation; the iPhone counts the link ready only when it opens. Stream links carry `[length:2][sealed record]`.
- **Peer Wi-Fi** ([LINKS.md](LINKS.md)): the Mac publishes `_topspot._tcp` with a session-derived tag and listens; the iPhone browses and dials every matching advertisement (`PeerCandidates`) pinned to the peer interface. Parameters prohibit cellular, loopback, wired, tunnel and expensive paths and every non-peer interface present at start; after connecting, `PathClassifier` refuses any connection that is not on `awdl*`/`llw*` or that uses the Personal Hotspot address range.
- **BLE data**: the same `SecureStreamSession` over the data characteristic, under the flow controller.
- **USB** ([USB.md](USB.md)): the Mac watches usbmuxd for exactly one iPhone and, only under USB only, connects to the iPhone's loopback listener on port 7893. The cable gets no trust; the bound handshake decides. Detach under USB only goes offline, never to another link.
- **iPhone egress**: mux streams for port 7890 go to the inherited `SOCKS5Server` with `listens = false` (nothing else on the phone can reach it) and `strictCellular = true` (no Wi-Fi fallback).

## Transports and policy

Modes (`DataMode`): **Auto** (peer Wi-Fi first, BLE fallback; never USB), **Bluetooth only**, **Peer-to-peer Wi-Fi only**, **USB only**. Manual modes constrain data, never control, and are never overridden. In Auto, `TransportCoordinator` ([D13](DESIGN.md#d13--transport-coordinator--2026-12-19)) feeds demand to `TransportPolicy` and turns a promotion (BLE → peer Wi-Fi) or demotion into a proposal over BLE control; `SessionMachine` does make-before-break and closes the old path after the gateway accepts. Thresholds (30 KB/s for 3 s, 64 KiB backlog up; under 10 KB/s for 60 s down; 1–60 s backoff) are untuned hypotheses.

## Resume across links

Both ends run a resumable inherited `Mux` named after the control session. When a different link becomes active, the iPhone sends its stream positions as the first record after the key confirmation, the Mac answers with its own, and each side resends only unconfirmed bytes ([D09](DESIGN.md#d09--session-continuity-reuses-the-inherited-mux--2026-12-19), [D11](DESIGN.md#d11--resume-protocol-across-links--2026-12-19), [D02](DESIGN.md#d02--sessions-outlive-individual-links-not-dead-sockets)). A suspended mux ends after 120 s; UDP is not retained. A mux belongs to one Mac. Wired in source, unproven.

## Demand measurement

`DemandMeter` ([D16](DESIGN.md#d16--demand-measurement--2026-12-19)) turns the Mac proxy's cumulative offered bytes and the BLE queue into one-second samples; it never uses link throughput. The gateway adds what only it sees, bytes queued toward the Mac and bytes from the Internet, and the Mac measures BLE control round trips with pings ([D18](DESIGN.md#d18--gateway-demand-and-control-round-trips--2026-12-19)).

## Tracing and evidence

`TraceRecorder` keeps typed, redacted events (no addresses, names, identifiers or payloads) with monotonic times on both ends; the user exports them with Copy diagnostics (Mac) or Share diagnostics (iPhone). `LifecycleTracer` only observes app and lock notifications. `TraceAnalysis`, `RecoveryExperiment` and `topspot-trace` align two traces and report outages and the first failing layer for the locked-screen trials ([D14](DESIGN.md#d14--locked-screen-evidence--2026-12-19), [W2 procedure](../evidence/W2-lock-trial-procedure.md)). Trial rules: [evidence/README.md](../evidence/README.md). First device run: [W1 procedure](../evidence/W1-first-demo-procedure.md).

## Status surfaces and safety

- Mac menu: status from `StatusPresentation` (Bluetooth control is never shown as Internet), mode picker, rates and bytes, pairing, keep-awake (idle-sleep assertion only, released on low battery or heat) ([D06](DESIGN.md#d06--small-native-ui)).
- iPhone: Start/Stop, paired Macs and removal, link and cellular state, heat and battery warnings, Pocket Mode (explicit, unlocked, restored on exit), Live Activity throttled by `ActivityThrottle`. Stop ends every link, the SOCKS server and the activity.
- System routing is design only: [ROUTING.md](ROUTING.md) and `RouteJournal` ([D15](DESIGN.md#d15--system-routing-ownership--2026-12-19)). No privileged helper is built or authorized; the Mac changes no system network state.
- Threat model and open gaps: [SECURITY.md](SECURITY.md) ([D05](DESIGN.md#d05--security-and-network-ownership)).

## What is compiled where

| Code | Linux CI (`.github/workflows/topspot-core.yml`, `swift test --package-path Packages/TopspotCore`) | Apple SDK |
|---|---|---|
| `TopspotCore`, `TopspotSecurity` (except Keychain), their tests, `TraceReport` | Compiled and tested ([CI record](../evidence/B1-D1-logic-ci.md)) | Not yet built |
| `TopspotBluetooth`, `TopspotNetwork`, `KeychainDeviceStore` | Compiled empty (`canImport`) | Never compiled |
| `Topspot/**` apps and widget, `Topspot.yml` | Outside CI | Never generated or compiled |
| Inherited `PassthroughCore` (`Mux`, `SOCKS5`, usbmuxd client) | Outside CI | Not built by Topspot yet |

The Linux tests are logic tests with fake clocks and simulated transports; they prove nothing about radios, AWDL, usbmuxd, lifecycle, energy or locked behavior. Next step is a first build on a Mac ([APPSTORE.md](APPSTORE.md) checklist, then the W1 procedure).

## Design decisions

[D01](DESIGN.md#d01--one-local-relationship) relationship · [D02](DESIGN.md#d02--sessions-outlive-individual-links-not-dead-sockets) sessions · [D03](DESIGN.md#d03--auto-policy-initial-hypotheses-only) Auto policy · [D04](DESIGN.md#d04--radio-and-execution-boundaries) radio limits · [D05](DESIGN.md#d05--security-and-network-ownership) security · [D06](DESIGN.md#d06--small-native-ui) UI · [D07](DESIGN.md#d07--platform-independent-control-core--2026-12-19) core · [D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19) pairing and encryption · [D09](DESIGN.md#d09--session-continuity-reuses-the-inherited-mux--2026-12-19) mux reuse · [D10](DESIGN.md#d10--separate-topspot-xcode-project--2026-12-19) Xcode project · [D11](DESIGN.md#d11--resume-protocol-across-links--2026-12-19) resume · [D12](DESIGN.md#d12--ble-flow-control--2026-12-19) BLE flow · [D13](DESIGN.md#d13--transport-coordinator--2026-12-19) coordinator · [D14](DESIGN.md#d14--locked-screen-evidence--2026-12-19) lock evidence · [D15](DESIGN.md#d15--system-routing-ownership--2026-12-19) routing · [D16](DESIGN.md#d16--demand-measurement--2026-12-19) demand · [D17](DESIGN.md#d17--gateway-client-ownership--2026-12-19) client ownership · [D18](DESIGN.md#d18--gateway-demand-and-control-round-trips--2026-12-19) gateway demand · [D19](DESIGN.md#d19--grace-and-recovery-run-until-re-authentication--2026-12-19) grace · [D20](DESIGN.md#d20--data-link-key-confirmation--2026-12-19) key confirmation

Later decisions refine earlier ones: D20 replaces D08's `topspot-data-v1` with `topspot-data-v2`, and D10's note that the Mac cannot open USB was overtaken by the usbmuxd client compiled into `TopspotMac`.
