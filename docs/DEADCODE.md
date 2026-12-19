# Dead-code pass (P2, worker BI, 2026-12-19)

Scope: Swift under `Packages/TopspotCore/Sources` (except `SecureStreamSession.swift` and
`SecureDataLink.swift`) and `Topspot/`. Nothing was compiled; every removal rests on text search.

## Method

A script listed every `func`, `var`, `let`, `case`, type and `init` declared in scope (2,526
declarations) and counted word-boundary references, comments stripped, across
`Packages/TopspotCore` (sources and tests), `Topspot/`, `Packages/PassthroughCore`,
`Topspot.yml` and `project.yml`. Further passes looked for stored properties that are written
but never read, enum cases that are only matched and never built, initializers whose labels no
call uses, and default parameters that no call passes. Each hit was checked by hand, and so
were names declared on several types (`reset`, `next`, `update`, `start`, `stop`, `validate`).

## Removed

| Symbol | File | Evidence |
| --- | --- | --- |
| `GatewayMachine.acceptedMode` (private) and its two writes | `TopspotCore/GatewayMachine.swift` | Only the declaration and two assignments; never read in sources, apps or tests. Not `Equatable` or `Codable`. |
| `ControlProbeConfiguration` (type, `init(interval:timeout:)`), `ControlLatencyProbe.configuration`, `ControlLatencyProbe.init(configuration:)` and its unreachable clamping | `TopspotCore/DemandMeter.swift` | Only ever built with defaults (`ControlLatencyProbe()` in `TransportCoordinator` and two tests); `configuration` never read outside the probe. Now `ControlLatencyProbe.interval` and `.timeout`, both 5 s, same comparisons. |
| `TransportCoordinator.init` parameters `meter:` and `probe:` | `TopspotCore/TransportCoordinator.swift` | No call passes either label (all callers in tests and `SessionDriver` pass `machine:`, `policy:`, `random:`). The properties now default to `DemandMeter()` and `ControlLatencyProbe()`, as before. |
| `RecoveryExperiment.overnight` parameters `duration:` and `burstDuration:` | `TopspotCore/RecoveryExperiment.swift` | Only call is `overnight(best:)` in `RecoveryExperimentTests`; both runs still use `overnightDuration` (8 h). Docs name only `overnight(best:)`. |

No doc names a removed symbol.

## Kept on purpose

- `RouteJournal.setPolicy`: no caller, but DESIGN.md (routing) names the opt-in fail-closed
  setting stored in the journal; this is its only setter.
- CoreBluetooth delegate methods (`centralManager…`, `peripheralManager…`,
  `peripheralIsReady`, `peripheralManagerIsReady`), `@main` app types, SwiftUI `body`,
  `LocalizedError.errorDescription`, `Decodable` `init(from:)`, `DeviceStore` requirements,
  `BLELinkCore` overrides (`canWrite`, `isLinkOpen`).
- `JournalProxyKind.web` and `.secureWeb`, `JournalFamily` cases: `Codable` raw values of the
  journal file format.
- Test-only public API (`RecoveryExperiment.matrix`, `overnight`, `lockSustainedTraffic`,
  `PeerCandidates.tracked`/`isRejected`/`succeeded`, `RouteJournal.ownedTargets`/`remaining`,
  `TraceAnalysis.estimateOffset`, …): tests use them, and no test may change.
- Unused labels of `DemandMeterConfiguration.init` (`quietRate`) and
  `GatewayDemandConfiguration.init` (`minimumInterval`, `timerSlack`, `heartbeatInterval`,
  `quietReadingsBeforeIdle`): the properties are read and tests pass the other labels; trimming
  part of a configuration init saves little and makes the two configuration types inconsistent.
- `ClientController.init(store:)` and `GatewayController.init(store:)`: only the default is used,
  but the parameter is the seam for a non-Keychain store.
- Imports: every module import in scope has at least one type or member used in its file.

## Line counts (the four changed files)

`DemandMeter` 358 → 344, `TransportCoordinator` 255 → 251, `GatewayMachine` 374 → 371,
`RecoveryExperiment` 185 → 183: 1,172 → 1,149 (−23).
