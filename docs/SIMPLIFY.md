# Simplification pass · Q1.5

Round 1, 2026-12-19, worker AH. Scope: trace, recovery, path, candidate, status, keep-awake, route
journal, control message, resume record and transport sources in TopspotCore; pairing, ledger,
secure control and device stores in TopspotSecurity; `topspot-trace`; and their tests. Goal: fewer
lines and one place per rule, with identical wire formats, trace text, CSV headers and tested
behaviour. Nothing here was compiled or run: the host has no Swift toolchain. The integrator must
run `swift build` and `swift test` in `Packages/TopspotCore` before relying on it.

## Line counts

Counted with `wc -l`.

| File | Before | After |
|---|---|---|
| TopspotCore/Trace.swift | 320 | 317 |
| TopspotCore/TraceAnalysis.swift | 768 | 689 |
| TopspotCore/TraceReport.swift | 1274 | 1232 |
| TopspotCore/RecoveryExperiment.swift | 197 | 198 |
| TopspotCore/RecoverySettings.swift | 249 | 250 |
| TopspotCore/Transport.swift | 82 | 75 |
| TopspotSecurity/Pairing.swift | 170 | 169 |
| 14 other in-scope sources (unchanged) | 2076 | 2076 |
| **Sources in scope** | **5136** | **5006** (−130) |
| Tests/TraceAnalysisTests.swift | 439 | 441 |
| Tests/TraceReportTests.swift | 465 | 454 |
| Tests/TransportTests.swift (new) | 0 | 22 |
| 14 other in-scope test files (unchanged) | 2274 | 2274 |
| **Tests in scope** | **3178** | **3191** (+13) |

The unchanged sources are PathClassifier, PeerCandidates, StatusPresentation, KeepAwakePolicy,
RouteJournal, ControlMessage, ResumeRecord, PairingFlow, PairingMessage, PairingLedger,
SecureControl, DeviceStore, KeychainDeviceStore and `topspot-trace/main.swift`.

## What changed and why it is safe

- **Unused public initializers removed** (−95 lines). `TraceAnalysis.AlignedEntry`, `Outage`,
  `DurationSummary`, `BLEFlowRun`, `BLEFlowSide`, `TraceReport.Screened` and `PooledSummary` are
  analysis results built only inside TopspotCore. A repository-wide search (apps, tools, tests)
  found no other constructor call. Each now uses the synthesized memberwise initializer; every
  internal call already passed its arguments in declaration order. `TraceAnalysis.Report` and
  `TraceReport.Trial` already worked this way. Initializers that tests use were kept, as were
  `ParsedTrace`'s, because `ParsedTrace` is an input to public `analyze` and `bleFlow`.
- **BLE flow summary: one delta type** (`TraceAnalysis.bleFlow`). Seven parallel per-sample arrays
  (three counters and four optional grant figures) became one array of a private `FlowDelta`, and
  `makeRun` takes 4 arguments instead of 11. Same arithmetic: saturating sums, counting again from
  zero after a reset, grant figures for a run only when every sample in it had grants.
- **One report constructor** in `TraceAnalysis.analyze`. The empty-trace path and the normal path
  build the `Report` through one local function, so the four line counts and two summaries are
  written once. An empty trace still gives no outages, zero times and empty summaries.
- **TraceReport helpers.** `Trial.flowSides`, `knownCreditModes`, `csvText`, `LineCounts(_:_:)` and
  the `--variant`/`--lifecycle` name lists each replace two copies. Runs of `out.append` with
  plain string literals became single `out += [...]` statements (−29 lines). The output text is
  unchanged.
- **Trace rounding.** `TraceRecorder.round` (millisecond resolution) is now internal and also
  used by `BLEFlowSample.age` and `TraceReport.record(of:)`, which had their own copies of the
  same expression. `entries(for:)` reuses `describe` for the `bleFlow` entry instead of rebuilding
  it.
- **`DataMode.allowedTransports`** is `Set(preference)`. The two switch tables were identical.
  New `DataModeTransportsTests` pins both, and that Auto never allows USB, because nothing tested
  the sets directly before.
- **`RecoverySettings` listener decision.** `peerWiFiListenerOnOpen` and `peerWiFiListenerOnClose`
  share one private condition, `keepsListener`, instead of two copies of the same guard.
- **`RecoveryExperiment` defaults** use `standardDuration` and `overnightDuration` instead of
  repeating `30 * 60` and `8 * 60 * 60`. The values are the same.
- **Pairing.** `PairingInitiator` stored its static private key but never read it. That property
  is removed. The offer layout `[ephemeral][static][nonce]` and its nonce-length precondition
  are now built in one place, `TopspotPairing.offer`. The one-use `tag` helper is inlined into
  `confirmation()`. Same bytes, same HMAC input.
- **Tests.** `TraceReportTests` had its own exact copy of the trace-line encoder in
  `TraceAnalysisTests`. Both now use one internal `traceLine`/`traceLines`. No test was removed
  and no expectation changed.

## API changes for the integrator

- Removed public memberwise initializers: `TraceAnalysis.AlignedEntry`, `.Outage`,
  `.DurationSummary`, `.BLEFlowRun`, `.BLEFlowSide`, `TraceReport.Screened`, `.PooledSummary`. No
  callers anywhere in the repository. If outside code ever needs to build these values, restore the
  initializer. No forwarders were needed.
- `TraceRecorder.round` changed from private to internal. That is not public API.
- No public symbol was renamed. Wire formats are untouched: control codec, `RecoverySettings` and
  `GatewayDemandReport` Codable, route journal, resume record, pairing messages and the ledger.

## Left alone on purpose

- **Hand-written Codable** in `RecoverySettings`, `CapabilityAdvert` and `GatewayDemandReport`.
  Synthesized Codable cannot give the same encoding: there is a version key with no stored
  property, short or renamed keys, `features` is left out when empty, values are range-checked on
  decode and missing booleans decode as false.
- **Envelope handling in `SecureControlInitiator`/`Responder`.** The kind parsing and `seal` are
  similar, but a shared helper that keeps the revoke-first check order costs about as many lines
  as it saves, and this is security code that cannot be compiled here.
- **`KeychainDeviceStore`.** Its query building repeats, but it is Apple-only and has never been
  compiled on an Apple SDK, so it was not touched.
- **`RecoverySettings` and `RecoveryExperiment.Strategy`** have the same five fields. Merging them
  (settings wrapping a strategy) would keep the public fields only through computed forwarders,
  which gives no net saving.
- **`PairingWindow` policy forwarders** (`failureLimit`, `failureSpan`, `lockout`). Tests and the
  iPhone app use them.
- **ASCII-digit checks** in `TraceAnalysis.plainCount`, `TraceReport.FieldReader.count`,
  `parseDecimal` and `AddressSyntax`. These are one-line expressions, and a shared helper would add
  lines. Revisit them if a fourth caller appears.
- **`JSONEncoder` with `.sortedKeys`** is set up in Trace, RouteJournal, ControlCodec,
  ResumeRecord and PairingLedger. A shared factory saves no lines across one module, and
  PairingLedger is in a different module.
- **Doc comments.** Almost all of them carry rationale, privacy or safety notes, or protocol
  references, so none were cut.

## Candidates outside this scope, for later rounds

- `SessionMachine.swift` (844 lines) and `BLEFlow.swift` (849): the largest remaining files.
  Look for repeated effect lists and counter bookkeeping.
- `DemandMeter.delta(from:to:)` counts from zero again after a counter reset, as
  `TraceAnalysis.counterDelta` does. One shared internal helper may fit both.
- If other modules need it, a shared sorted-keys JSON encoder in TopspotCore could replace the
  five local setups listed above.
