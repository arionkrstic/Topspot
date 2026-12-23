# Topspot · project map

Native refinement: `GatewayPairingPhase` and `PairingPresentationClock` keep iPhone pairing guidance current; `RelayRateInterval` serves the phone and PiP; USB watcher generations and shared demand probe activation retire stale observations. [Exact scope and Apple handoff](../evidence/NATIVE-REFINE.md).

Native polish: `GatewayReadout` drives iPhone next steps and `MacMenuProfile` keeps the Mac menu and menu-bar icon consistent by build profile. `GatewayRefreshGate` separates queued observations from display submission. [Evidence and runnable checks](../evidence/NATIVE-POLISH.md).

R1.1 experiments: `TrafficMovie` and `TrafficPiP` present aggregate rates; `BackgroundTraffic` measures sampler gaps. `NativeRouteInventory` collects address-family flags. `VPNLinkLease` is experimental, disabled in normal builds. [Checks and boundaries](../evidence/RELAY-DISPLAY.md).

R1.1 lifecycle follow-up: `PocketConsent` scopes display requests to the local live connection generation; `TrafficPiPLifetime` and `RelayProgressWindow` own display and counter transitions. Profile-specific phone plists are checked by `tools/apple-smoke.py`. [Portable fixtures and Apple handoff](../evidence/RELAY-DISPLAY.md#r11-follow-up--2026-12-22--offline-integration).

Routed follow-up: `NativeRouteSession` schedules `RouteTrial` verification. `PhoneLabels` formats Mac-local aliases. `GatewayMachine` and `GatewayController` handle background transitions. `RelayLight` draws the Live Activity. [Physical evidence and regression commands](../evidence/FOREGROUND-ROUTING.md).

Phone DNS (R1.1): `SOCKS5Server` → `DNSRedirect` → `CellularDNS.swift` in `Packages/PassthroughCore`. Tests: `TopspotEgressPolicyTests.swift`; [scope and limits](../docs/SOCKS-PRIVACY.md).

Direct Mac DNS (D35): `MenuView` → `RouteTrial` → `RoutingHelperClient` → `RouteIPC` → `PassthroughRouteEngineAdapter` → `NativeRouteCoexistence`. See [resolver selection](../docs/ROUTING.md) and `tools/tests/dns-startup/`.

Current native Connect: `TopspotDirect.yml` → `Topspot/RoutingHelper/PassthroughRouteEngineAdapter.swift` → `macOS/Helper/TunnelEngine.swift` plus `EngineProcess.swift` / `StagedEngines.swift`. [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md).

| Location | Responsibility |
|---|---|
| `Topspot/RoutingHelper`, `Topspot/RoutingIPC`, `Topspot/macOS/RouteTrial.swift` | Native Mac routing, narrow IPC and direct-distribution Connect lifecycle (D34); legacy timed trial is historical. `swift test --package-path Packages/TopspotCore --filter RoutingSafetyTests` tests policy, not Darwin cleanup. |
| [Homepage](../README.md) · [Plan](../ROADMAP.md) | Live states, checks and history · dependencies and stop rules. |
| [Board](BOARD.md) · [Rules](../AGENTS.md) · [Work log](WORKLOG.md) · [Claude entry point](../CLAUDE.md) | Ownership, permissions and handoff; append-only handoffs; required reading for coding agents. This page indexes paths. |
| [Design](../docs/DESIGN.md) · [Architecture](../docs/ARCHITECTURE.md) | D01–D29 decisions (append-only; D23 lists corrections) · one-page overview of the code. |
| [Links](../docs/LINKS.md) · [USB](../docs/USB.md) · [Routing](../docs/ROUTING.md) · [Security](../docs/SECURITY.md) · [Recovery](../docs/RECOVERY.md) · [SOCKS privacy](../docs/SOCKS-PRIVACY.md) | Per-link settings and trials · cable path · system routing plan · threat model and gaps · W2 recovery switches · inherited SOCKS logging and DNS options. |
| [Efficiency](../docs/EFFICIENCY.md) · [Simplify](../docs/SIMPLIFY.md) | P2 speed, wakeups, radio and benchmarks (PERFORMANCE, POWER, APP-POWER and RADIO.md only point there) · line-count passes and their risks. [Build risks](../docs/BUILD-RISKS.md): uncertain spots for the first Apple build. |
| [App Store](../docs/APPSTORE.md) · [Privacy draft](../docs/PRIVACY-TOPSPOT.md) · [Help draft](../docs/HELP.md) | Permissions, entitlements, first-build checklist · user-facing drafts. `docs/APP_STORE.md`, `docs/PRIVACY.md` and root `SECURITY.md` are inherited Passthrough pages. |
| [Upstream](../docs/UPSTREAM.md) · [Evidence](../evidence/README.md) | Exact source symbols, license decisions, modified upstream files · trial protocol, procedures, templates, [topspot-trace](../evidence/tools.md), [CI record](../evidence/B1-D1-logic-ci.md). |
| [Guard](../.githooks/pre-commit) · [Progress CI](../.github/workflows/progress.yml) | Run `sh .githooks/pre-commit` staged or supply `BASE HEAD`. Python 3: [checker](check_progress.py), `python3 agents/test_progress.py` for isolated Git fixtures. |
| `Packages/TopspotCore/Sources/TopspotCore/` | Foundation-only core (D07). Session: `SessionMachine`, `GatewayMachine`, `SessionDriver`, `GatewayDriver` ([adoption record](../docs/GATEWAY-DRIVER.md)), `StatusPresentation`. `CounterIncrease` (shared counter delta). Control and transport: `ControlMessage` (messages, codec), `Transport` (modes, `TransportResolver`), `TransportPolicy` (Auto, D03), `TransportCoordinator` (D13), `DemandMeter` and `GatewayDemand` (D16, D18), `Backoff`. BLE: `BLEFraming`, `BLEFlow` (D12, D21). Links: `PeerCandidates`, `PathClassifier`, `ResumeRecord` (D11). Evidence: `Trace`, `TraceAnalysis`, `TraceReport`, `RecoveryExperiment`, `RecoverySettings`, `Heartbeat` (D14, D22). Other: `RouteJournal` (D15), `KeepAwakePolicy`, `ActivityThrottle`. |
| `Packages/TopspotCore/Sources/` other targets | `TopspotSecurity/`: `Noise`, `Pairing`, `PairingMessage`, `PairingFlow`, `PairingLedger`, `SecureControl`, `SecureDataLink`, `SecureStreamSession` (D20), `BluetoothDataChannel` ([adoption record](../docs/BLE-DATA-CHANNEL.md)), `DeviceStore`, `KeychainDeviceStore` (D08). `TopspotBluetooth/`: `BLELinkCore`, `ControlCentral`, `ControlPeripheral`, `GATT` (uncompiled). `TopspotNetwork/PeerWiFiLink.swift`: peer Wi-Fi and USB listeners, dialer, `SecureConnection` (uncompiled). `topspot-trace/`, `topspot-bench/`: command-line tools. |
| `Packages/TopspotCore/Tests/`, `.github/workflows/topspot-core.yml` | `TopspotCoreTests/` and `TopspotSecurityTests/`, shared helpers in each `Support.swift`. Run `swift test --package-path Packages/TopspotCore`; CI runs it on Linux plus the benchmark. |
| `tools/` | `bench-ab.sh` and `bench-compare.py`: A/B benchmark of two commits on one machine (P2.6). `noise-ref/`: independent Python Noise KK reference for test vectors. Development only. |
| `Topspot.yml`, `Config/Topspot.xcconfig`, `Topspot/` | Topspot Xcode project (D10): `Topspot/macOS/` menu bar client (`ClientController`, `MenuView`, `LocalProxy` loopback SOCKS entry, `USBLink`, `KeepAwake`), `Topspot/iOS/` gateway (`GatewayController`, `GatewayView`, `PocketModeView`, `DeviceConditions`, `LifecycleTracer`, `GatewayActivity`), `Topspot/Widgets/` and `Topspot/Activity/` Live Activity, `Topspot/Shared/` (`RecordByteStream`, `ResumeBridge`, `SessionSupport`). Generate with `xcodegen generate --spec Topspot.yml`. Apple SDK compile status and physical limitations are tracked in the restore handoff. |
| `project.yml`, `Config/`, `Packages/PassthroughCore/` | Inherited targets, signing, Swift modules and tests. Review graph before `swift test --package-path Packages/PassthroughCore`. |
| `macOS/App/`, `macOS/Helper/`, `iOS/App/`, `iOS/Tunnel/` | Inherited session coordinator, routes, proxy host and extension. See Upstream for symbol map. |
| `Vendor/`, `scripts/`, `passthrough`, `protocol/`, `Spikes/` | Dependencies, build scripts, CLI, wire docs and experiments. Not cleared for automatic use. |
| `android/`, `windows/`, `site/`, other guides | Inherited reference, outside initial target. Original workflows and README on `baseline/passthrough`. |

Add new module entry points, dependencies, decisions, interfaces and tests here or in linked maps.
