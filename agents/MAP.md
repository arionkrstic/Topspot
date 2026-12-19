# Topspot · project map

| Location | Responsibility |
|---|---|
| [Homepage](../README.md) · [Plan](../ROADMAP.md) | Live states, checks and history · dependencies and stop rules. |
| [Board](BOARD.md) · [Rules](../AGENTS.md) | Ownership, permissions and handoff. This page indexes paths. |
| [Work log](WORKLOG.md) · [Claude entry point](../CLAUDE.md) | Append-only handoffs and required reading for coding agents. |
| [Design](../docs/DESIGN.md) | D01 architecture, D02 session, D03 policy, D04 runtime, D05 trust, D06 UI. |
| [Upstream](../docs/UPSTREAM.md) · [Evidence](../evidence/README.md) | Exact source symbols, license decisions, build recipes · trial protocol and gates. |
| [Guard](../.githooks/pre-commit) · [CI](../.github/workflows/progress.yml) | Run `sh .githooks/pre-commit` staged or supply `BASE HEAD`. Python 3: [checker](check_progress.py), `python3 agents/test_progress.py` for isolated Git fixtures. |
| `Packages/TopspotCore/` | New Foundation-only core (D07). `SessionMachine.swift` session invariants and status, `ControlMessage.swift` BLE control messages and codec, `Transport.swift` modes and `TransportResolver`, `TransportPolicy.swift` Auto demand policy, `Backoff.swift` bounded jitter. Also `GatewayMachine.swift` (iPhone session), `BLEFraming.swift` (fragments, reassembly, outbox), `SessionDriver.swift` (adapters, wakes), `PathClassifier.swift`, `StatusPresentation.swift`, `ResumeRecord.swift` (M1, D11). `Sources/TopspotBluetooth/` CoreBluetooth central and peripheral (uncompiled). `Sources/TopspotNetwork/` Network.framework peer Wi-Fi and USB links (uncompiled). `Sources/TopspotSecurity/` Noise KK (`Noise.swift`) and SAS pairing (`Pairing.swift`), encrypted control (`SecureControl.swift`), data-link binding and sealed records (`SecureDataLink.swift`), pairing window and confirmation (`PairingFlow.swift`), D08. Tests in `Tests/TopspotCoreTests/` and `Tests/TopspotSecurityTests/`. Run `swift test --package-path Packages/TopspotCore`; CI: `.github/workflows/topspot-core.yml` (Linux). |
| `Topspot.yml`, `Config/Topspot.xcconfig`, `Topspot/` | Topspot Xcode project (D10): `Topspot/macOS/` menu bar client (`ClientController.swift` wires ControlCentral, SessionDriver, pairing and data links; `MenuView.swift`), `Topspot/iOS/` gateway (`GatewayController.swift`, `GatewayView.swift`, `PocketModeView.swift`). `Topspot/macOS/LocalProxy.swift` loopback SOCKS entry; `Topspot/Shared/RecordByteStream.swift` bridges sealed links to the inherited `ByteStream`/`Mux`. Generate with `xcodegen generate --spec Topspot.yml`. Not yet compiled. |
| `project.yml`, `Config/`, `Packages/PassthroughCore/` | Targets, signing, Swift modules and tests. Review graph before `swift test --package-path Packages/PassthroughCore`. |
| `macOS/App/`, `macOS/Helper/`, `iOS/App/`, `iOS/Tunnel/` | Session coordinator, routes, proxy host and inherited extension. See Upstream for symbol map. |
| `Vendor/`, `scripts/`, `passthrough`, `protocol/`, `Spikes/` | Dependencies, build scripts, CLI, wire docs and experiments. Not cleared for automatic use. |
| `android/`, `windows/`, `site/`, other guides | Inherited reference, outside initial target. Original workflows and README on `baseline/passthrough`. |

Add new module entry points, dependencies, decisions, interfaces and tests here or in linked maps.
