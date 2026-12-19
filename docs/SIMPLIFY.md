# Simplification passes (Q1.5, P2.3)

Compact record of the line-count passes of 2026-12-19. Every pass aimed at fewer lines and one place
per rule, with the same wire formats and stored encodings, trace text, Markdown and CSV, usage and
error text, effects and their order, wake times, timers, security checks and user-visible strings;
any deliberate behaviour change is named below. Per-file line tables, call-site lists and each
pass's original "risks for the first build" list are in the commits named in the table and in
[agents/WORKLOG.md](../agents/WORKLOG.md). Speed and power work is in [EFFICIENCY.md](EFFICIENCY.md).

**Compiled state.** No pass was compiled where it was written (no Swift toolchain). Linux CI
compiles and tests `TopspotCore`, `TopspotSecurity` and their tests: 533 tests, 0 failures at
c214ac0 (run 50463224044), which covers every Linux-side pass below, so their compile risks are
closed. The Apple-only code (`Topspot/` apps, `TopspotNetwork`, `TopspotBluetooth` including
`BLELinkCore`, `KeychainDeviceStore`) has never been built. Its risks, including a verdict on every
Apple-side item the passes listed, are in [BUILD-RISKS.md](BUILD-RISKS.md); the few it does not
cover are under [Open items](#open-items).

## Passes

Lines counted with `wc -l` over the pass's scope at its start and end. Scopes overlap, so totals do
not add up across rows.

| # | Pass | Worker | Scope | Lines before → after | Commit |
|---|---|---|---|---|---|
| 1 | Q1.5 round 1 | AH | Trace, recovery, transport and pairing sources (TopspotCore, TopspotSecurity, `topspot-trace`) | 5136 → 5006 (−130); tests 3178 → 3191 (+13) | 8ddb92b |
| 2 | P2.3 state machines | AI | Session and gateway machines, transport coordinator and policy, meters, heartbeat, driver, journal | 3683 → 3585 (−98) | 7de9280 |
| 3 | P2.3 network link | AL | `PeerWiFiLink.swift`, `PeerCandidates`, `PathClassifier` | 1143 → 1097 (−46) | cdd75b1 |
| 4 | P2.3 BLE flow and adapters | AJ | `BLEFlow`, `BLEFraming`, `ControlCentral`, `ControlPeripheral`, `GATT`, new `BLELinkCore` | 2014 → 1952 (−62) | cdd75b1 |
| 5 | P2.3 apps | AK | Swift under `Topspot/` | 3533 → 3523 (−10; controllers −92) | 3d82756 |
| 6 | P2.3 trace, report and pairing, second pass | AT | Trace, report, recovery, transport, pairing sources, `topspot-trace` | 3949 → 3744 (−205; TraceReport 1232 → 1093) | ceb1bd6 |
| 7 | P2.3 apps, third pass | AW | Swift under `Topspot/` | 3670 → 3566 (−104) | 59ba374 (notes in 1136261) |
| 8 | P2.3 tests | AV | Test files outside nine held by AU | all tests 13,385 → 13,324; 503 `func test` before and after | 1136261 |
| 9 | D1 deadline and third machine pass | AU | `SessionMachine` 851 → 829 (after about +30 for D29), `BLEFlow` 828 → 813 | 1679 → 1642 (−37) | 1136261 |
| 10 | P2.3 tests, round 2 | BB | Every test file | 13,558 → 13,362 (−196); 511 `func test` before and after | 8208278 |
| 11 | P2.3 core pass four | BA | TopspotCore except SessionMachine, BLEFlow, SessionDriver, Trace, TraceReport | 4326 → 4186 (−140) | 8208278 |
| 12 | P2 network and BLE adapters, two app fixes | BC | `PeerWiFiLink.swift`, `TopspotBluetooth/` (+3 app files) | adapters 1629 → 1553 (−76; BLE −101, PeerWiFiLink +25 with N1 and N2) | 242ac15 (notes in 8208278) |
| 13 | P2 trace, report and driver, third pass | BE | `Trace`, `TraceReport`, `SessionDriver`, `topspot-trace` | 1657 → 1635 (−22) | 76e3056 |
| 14 | P2 tests, round 3 | BX | Security test target (shared reference reader); core target checked | security tests 5280 → 5005 (−275), core tests 12,146 unchanged; 179 + 446 `func test` before and after | this round |
| 15 | P2 drivers and gateway machine | CF | `GatewayDriver`, `SessionDriver`, `TransportCoordinator`, `GatewayMachine`, `CounterIncrease` | 1130 → 1071 (−59) | this round |
| 16 | P2 tests, round 4 | CH | Core test target (gateway and driver bring-up helpers) | 13,917 → 13,859 (−58); 466 `func test` before and after, per file unchanged | this round |
| 17 | P2 security sources | CM | `TopspotSecurity` except `KeychainDeviceStore` | 1954 → 1851 (−103; Noise 392 → 365, SecureStreamSession 219 → 203, PairingFlow 182 → 166, DeviceStore 95 → 81) | this round |
| 18 | P2 trace, report and journal, fourth pass | CQ | `TraceReport`, `TraceAnalysis`, `RouteJournal`, `topspot-trace` | 2207 → 2069 (−138; TraceReport 1078 → 1020, TraceAnalysis 654 → 596, RouteJournal 443 → 425, main 32 → 28) | this round |
| 19 | P2 tests, round 5 (shared BLE reference) | CS | Both test targets: BLE fast-path, receive-path, copy-fix and decoder-fuzz helpers | 22,924 → 22,823 (−101; core 16,033 → 15,936, security 6,891 → 6,887); 733 `func test` before and after, per file unchanged | this round |
| 20 | P2 BLE path after the speed passes | CU | `BLEFlow`, `BLEFraming` | 1246 → 1188 (−58; BLEFlow 847 → 820, BLEFraming 399 → 368) | this round |

Pass 14 notes: the three identical reference readers of `StreamReceivePathTests`, `SmallReadTests` and `OneReadPathTests` are one `ReferenceReader` with one per-read check, run and stream type in the security `Support.swift`; their read splitters, delivery forms and plaintext patterns stay per file (different on purpose), with every seed and draw order unchanged.
Hex, SHA-256, fixed-key and fixed KK transport helpers of `DataPathAllocationTests`, `SealPathTests`, `NoiseTests` and `OneReadPathTests`, and the SplitMix64 copies (`AdversarialTests` keeps its fuzz extras as an extension), moved to Support.
The core target's new fakes (`ReentrantApp`, `GatewayDriverApp`, `IdleWorld`'s one-timer-per-end clock) record or fire wakes differently from `FakeScheduler` and `TimerQueue`, so they stay apart. Not compiled here.

Pass 15 notes: no shared run queue for the two drivers: the common part is a busy flag and a five-line drain loop, and a helper would have to be a class (a re-entrant post into a driver's stored struct is an exclusivity fault) whose lines exceed what it removes; their status latches also differ (the Mac's reports its first status, the gateway's does not).
`GatewayMachine.loseControl` now ends a pairing hold itself, so `controlLost` and the D31 reconnect path share one call (the authentication expiry already required no pairing), and `expireArm` ends in `disarm()`; `nextDeadline` reads `armedDeadline` directly, which `armed`'s `didSet` keeps nil when nothing is armed.
The `usbAttachment` and `localTransportsChanged` closes stay as they were: unlike `disarm()` they close an arm even when it is the active transport. Not compiled here.

Pass 16 notes: one `authenticatedGateway` (optionally cellular first, optionally serving peer Wi-Fi from proposal 1) replaces the bring-ups of `GatewayMachineTests`, `ReconnectGraceTests`, `CandidateDeadlineTests`, `SoakRegressionTests`, `ControlDeadlineTests` and `DriverPairSoakTests`, with every event, time and peer unchanged; `propose`, `otherMac`, `graceSeconds`, `everyMode`, `encoded`, `controlFrame`, `connectDriver` and `bringOnline` moved to Support.
Kept apart on purpose: `GatewayMachineTests.controlUp` (stops before authentication), `ControlDeadlineTests.startedGateway` (start only; its unused deadline parameter removed), `GatewayDriverTests`' step lists (carry a cable and an advert), the soaks' own peer IDs and epsilons (1e-6 and 1e-9), RecoverySettings' driver starts (repeated or refused connects), and the demand-reading builders (different labels and defaults).
Wake fakes stay apart: `FakeScheduler` holds and fires, `ReentrantApp` only records, `GatewayDriverApp` can fire inside `schedule`, `DuoWake` keeps only the latest. No dead private helper found. `onlineOnPeerWiFi` now marks ready the accepted proposal's transport (peer Wi-Fi in both of its tests) and fails if none came. Not compiled here.

Pass 17 notes: the four KK message steps share `writeMessage`, `readEphemeral` and `mixDH` (same checks, errors, mix order and bytes; `readEphemeral` takes the key and payload from slices of the message instead of copying it whole to `[UInt8]` first); `DeviceStore.identity()` tells a missing ledger from an unreadable one with `Result` instead of a `do`/`catch`; pairing and envelope kind bytes are raw-valued enums (4–8, 1–3 unchanged); failure resets are tuple assignments; one-statement bodies sit on one line. No speed shape (#19–#34) touched.
Bound checks kept though another check covers them on the codec path, since tests and other callers reach them directly: `NoiseTransport.open(sealedAfterNonceIn:)`'s 65,535 bound and `CipherState`'s tag-length check (the codec's `recordSize` already enforces both), `seal`'s bound (codec chunks are already below it), `PairingParsing`'s offer length (`PairingMessage` checks it first) and the responder's small-order key filter (`NoiseKKHandshake` refuses those too).
Kept apart: `SecureControlInitiator`/`Responder` `seal` and envelope parsing (a shared helper costs as many lines and would widen access to `transport`); the two `CipherState.decrypt` forms (P2.1 fifth pass). Not compiled here.

Pass 18 notes: the run and path tables of the flow section are one `sideTable` (same headings, rows, 50-row limit and overflow rows, whose trailing empty cells are now counted from the column list), and every Markdown table header whose separator was a separate line comes from `tableHead`; `FlowTotals` sums a side's or a run's deltas in one ordered saturating pass instead of seven, and `combine` builds both the grant increases and the grant sums; `pool` groups with `Dictionary(grouping:)` (order within a group unchanged, groups sorted as before).
Public inits keep their signatures with tuple-assignment bodies; same-type stored properties share one declaration in their original order, so memberwise inits, synthesised `Equatable` and the journal's synthesised `Codable` (already sorted-keys via `TopspotJSON.encoder`) are unchanged. `RouteJournal.setPolicy`, the version-before-body header check and the fail-closed comments stay. Not compiled here.

Pass 19 notes: `BLEFastPathTests` and `BLEReceivePathTests` had semantically identical reference fragmenters and reassemblers (dictionary vs list of partials, same checks, drops, errors, expiry order and byte counts), now one `bleRefFragments`, `BLERefReassembler`, `BLERefOutcome`, `bleRefOutcome` and `bleRefSlice` in the new `BLETestReference.swift`; the fast-path test compares expiry as raw channel values. `BFPRandom` was SplitMix64 with positive bounds only, so it is `SplitMix64` with the same seeds and draws; `DFSource` and `SDFSource` are typealiases of `SplitMix64` with private extensions (same draws); `copyFixSlice` is `bleRefSlice`; `sdfHex` and a `NoiseTests` inline are the security `hexString`, which `sha256Hex` uses; two inline `[1] + JSON` frames use `controlFrame`.
Kept apart on purpose: `BRPRandom` (xorshift64*, its seeds' draws would change); each file's slice padding (`bfpSlice` 0xA5/0x5A, `brpSlice` 0xEE/0x11, `dfSlice` index 3 then 0xDD stay as one-line wrappers); the fuzz mutators (`FuzzTests` and `AdversarialTests` are identical but in different targets with no shared test module, `DFSource`'s case order and `SDFSource`'s six kinds and boundary bytes differ); `DFOutcome`/`SDFOutcome` (string errors, two targets); `GapApp` (logs differently from `FakeScheduler`); grant-fragment builders (different write lengths and IDs).
New top-level names: `bleRef*`/`BLERef*` (core), `hexString` (security); a new file declaring one clashes. Not compiled here.

Pass 20 notes: helpers left behind by the BLE speed passes (#36–#54) folded into their callers: `BLEReassembler.acceptExpired` into public `accept` (which now calls `accept(bytes:)` itself), the private `dropUnreleased` into public `cancelPendingData` (also called by `cutPendingData` and `failing`), and `BLEFlowConfiguration.wireLength` and `largestGrantMessage` into `worstCaseWireLength`, `controlWireLength` and the initializer.
`wireLength`'s clamp to `minimumWriteLength` is gone because both callers already pass at least 20 (the outbox's write length is clamped in `init` and `updateMaximumWriteLength`), so every byte count is unchanged; `accept(bytes:)` picks its slot with a ternary instead of a switch, same calls in the same order.
The rest is short guards, `BLEQueue` resets and multi-field clears on one line (tuple assignments); no copy-avoiding shape, pointer parse, in-place partial, `take`/`headEquals`, push-side compaction, stored message ID, debug assert or #N, D or B2.x comment touched. Not compiled here.

## Defects and follow-ups found by the passes

- **Fixed (integrator, round 14):** both apps' Bluetooth data send stored the session before taking its output, so the stored copy kept sent bytes and the next send would repeat them and break the link; present since BLE data was first wired (0b9f775). Send and receive now also leave the session as the sole owner while it works, so a held partial record is not copied on every read. Since B2 both apps hold the session in `BluetoothDataChannel`, a class that takes the output itself, so no copy can be stored back.
| Found in | Item | Status (checked against source) |
|---|---|---|
| AL | `NWBrowser` kept browsing after `PeerCandidateConfiguration.maximumAttempts` was spent, for up to `attemptTimeout` (6 s) | Fixed in the pass: browsing stops once the attempt budget is spent |
| AL | docs/LINKS.md and SECURITY.md gap 8 still called the removed raw USB path "kept for compatibility" | Fixed: gap 8 says the `onConnection` path was removed in P2.3 |
| AU | `SessionDriver` did not trace the new connect timeout | Fixed: `SessionDriver.post` emits `.controlTimeout(.connect)` |
| BA | `Trace.swift` built a sorted-keys `JSONEncoder` per export | Fixed by BE: `TopspotJSON.encoder` |
| AV | Test duplicates in AU's files (`fixedKey`, `frame`, `SoakRandom`, `RecoveryFake*`) | Fixed by BB |
| AW | Mac pairing ignored a failed `store.addPaired` and showed "Paired."; iPhone `GatewayView.rate` trapped on a non-finite rate | Fixed by BC (behaviour changes, below) |
| AH | Candidates for later rounds: `SessionMachine` and `BLEFlow` (largest files); one shared sorted-keys JSON encoder | Done (AI, AJ, AU; `TopspotJSON` by BA) |
| AH | `DemandMeter.delta(from:to:)` and `TraceAnalysis.counterDelta` both count from zero after a counter reset; one helper may fit both | Fixed by BO: same arithmetic, so both use internal `counterIncrease(from:to:)` (CounterIncrease.swift), which also reports the restart; the meter keeps its own restart counting, `counterDelta` is gone; `CounterDeltaTests` pin nil, equal, `UInt64.max` and wrap cases and both callers |
| AT | Synthesized `Decodable` on `PairingLedger` with defaulted `var` fields: a saved ledger missing `failures` or `lockoutCount` must still fail safe | Fixed by BO: missing keys, nulls, wrong types and truncations already failed safe (the synthesized decoder ignores the defaults); two unsafe cases fixed in `decode`: a stored time beyond ±1e12 s now fails safe (`lastSeen` 1e300 loaded unlocked through rounding), and an over-long lockout is shortened from the later of `lastSeen` and now (from an impossibly old `lastSeen` it loaded unlocked); `PairingLedgerFailSafeTests` |

## Per-event work the passes removed

Side effects on speed and power, from reading the code, not measured. The larger changes are in
[EFFICIENCY.md](EFFICIENCY.md).

- AK: the BLE backlog keeps a running byte count (now `BluetoothDataChannel.backlogBytes`, B2), so an
  append and the 1 s or 4 s demand sample no longer sum the whole BLE backlog with `reduce`.
- AL: the `PeerCandidates` in-flight count allocates no array per `next`; BC: `PendingLinks.cancelAll`
  cancels from the dictionary's values without building an array.
- AW: the Mac's `sampleDemand` reads `central.flowMetrics` once instead of twice (the queue age is
  taken a few microseconds earlier); `LocalProxy` does one fewer counter write per accepted
  connection.
- BA: `ControlCodec` no longer builds a `JSONEncoder` per control message sent and a `JSONDecoder`
  per message received (`TopspotJSON`); `ResumeRecord.decode` passes the body slice instead of a
  copy; `Deadline.earliest`, run after every machine event, uses a lazy `compactMap` instead of a
  second array; `TraceAnalysis` peaks and counts use lazy views; `DemandMeter` keeps the gateway
  report and its receive time in one optional pair.
- BE: `TraceRecorder` became a ring (pass 13); `record(_:now:)` builds no array per event
  (`entries(for:)` is gone); `isSafeKind` and `isSafeValue` read the scalar view directly instead of
  copying scalars into an array and building a punctuation `Set` per screened line; the export
  encodes in one `compactMap`, and the screener uses `TopspotJSON.decoder` instead of a new decoder
  per pass and per `rejectionReason(forLine:)` call.

## Open items

- First run on Apple hardware (behaviour, not compile, so not in BUILD-RISKS):
  - Exclusivity: `sealCredit`, `seal` and every app callback run outside any access to the BLE
    `flow`. If a debug build reports an exclusivity violation, look first at a callback inside a
    `pumping` or `reportingFailure` closure in `BLELinkCore`: none should run there.
  - Reentrancy: `BluetoothDataChannel.drain` reads the head, calls `write`, then removes it, and
    ignores a drain from inside `write` (B2), so an adapter that called `onDataSpace` synchronously
    from inside `send` would no longer offer a chunk twice; neither adapter does today.
- If strict concurrency is ever turned on and Foundation's coders are not `Sendable` there, mark
  `TopspotJSON.encoder` and `.decoder` (`static let`, no per-call state) `nonisolated(unsafe)`.
- Test helpers declared at top level: `mac`, `wakes`, `sessionWake`, `gatewayWake`, `onlineMachine`,
  `coordinatorOnBluetoothInAuto`, `SessionHandling`, `TimerQueue`, `FakeControl`, `FakeData`,
  `FakeScheduler`, `SplitMix64`, `patternBytes`, `drain`, `plaintextPair`, `grantedPlaintextPair`,
  `traceLine(s)` in TopspotCoreTests; `SteadyRandom`, `repeatedKey`, `framed`, `unframed`,
  `streamClient`, `streamGateway` in TopspotSecurityTests. A new file declaring one of these clashes.
  `SessionHandling` conformances need `SessionMachine` and `TransportCoordinator` to keep
  `mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect]`.

## Notes per pass

Only what a future reader needs: behaviour that differs or is easy to break, and what was left
alone on purpose with the reason.

### 1 · Q1.5 round 1 (AH)

- Removed unused public memberwise initializers (no callers anywhere): `TraceAnalysis.AlignedEntry`,
  `.Outage`, `.DurationSummary`, `.BLEFlowRun`, `.BLEFlowSide`, `TraceReport.Screened`,
  `.PooledSummary`. Restore one if outside code ever needs to build these values. `ParsedTrace`'s
  initializers stay (input to public `analyze` and `bleFlow`). `TraceRecorder.round` became internal.
- `DataMode.allowedTransports` is `Set(preference)`; new `DataModeTransportsTests` pins both and
  that Auto never allows USB. `PairingInitiator` lost a stored static key it never read; the offer
  layout `[ephemeral][static][nonce]` is built once in `TopspotPairing.offer`.
- Left alone: hand-written Codable in `RecoverySettings`, `CapabilityAdvert` and
  `GatewayDemandReport` (version key with no stored property, short or renamed keys, `features`
  omitted when empty, range checks on decode, missing booleans as false: synthesized Codable cannot
  do this); envelope handling in `SecureControlInitiator`/`Responder` (a helper keeping the
  revoke-first check order saves nothing, and it is security code); `KeychainDeviceStore`
  (Apple-only, never compiled); merging `RecoverySettings` with `RecoveryExperiment.Strategy`
  (forwarders cost what they save); `PairingWindow` policy forwarders (tests and the iPhone use
  them); one-line ASCII-digit checks (revisit at a fourth caller); doc comments (they carry
  rationale, privacy or safety notes).

### 2 · State machines (AI)

- `SessionMachine` has one fallback path, `replaceFailed`, for a rejected proposal, an unanswered
  proposal (D1.6) and a failed or late candidate (D1.5); `fallBack` adds the bounded data retry
  for the last two, and a rejection sets `peerRejectedMode` instead. `GatewayMachine.dropClient`
  replaces four copies of the client teardown; on stop the goodbye is still decided first.
- Removed public initializers with no outside callers (`DemandMeasurement`, `DemandStep`,
  `JournalEntry`) and `ObservedNetworkState.value(for:)`. `TransportPolicy.promotionRetryNotBefore`
  and `SessionDriver.lastRecommendation` became stored `public private(set)` properties.
- Left alone: `DemandMeter.record` keeps two separate delta statements (folding them into
  `windowUp &+= delta(...)` mixes an inout access with a mutating call; BA kept this too);
  `RouteJournal.setPolicy` has no caller yet but is the only way to change an existing journal's
  failure policy, which the fail-closed opt-in needs; the `expire…` handlers and `heartbeatTick`
  keep their own guards, as the protective checks for each deadline.

### 3 · Network link (AL)

- `PendingLinks<Key>` holds handshake attempts in flight and turns `SecureConnection` events into
  one end per attempt; a report counts only while that exact link is held (`links[key] === link`),
  so a cancelled, timed-out or replaced attempt reports nothing. `HandshakeListener` holds the
  W1.2/S1.4 listener rule once (generation, `maximumPending`, per-attempt `handshakeTimeout`, first
  ready binds, refusal while bound or full); BC later made it the listeners' base class.
  `PeerWiFiListener` still creates SecureConnections with the 10 s ready timeout, `USBDataListener`
  with 5 s. One `tcpParameters(keepaliveIdle:)` builds both (peer link keepalive 10 s, USB none).
- Removed the pre-S1.4 `USBDataListener.start(port:)` and `onConnection`, which handed raw,
  unauthenticated loopback connections to the app; nothing used them.
- Left alone: `PeerWiFiListener` keeps its Bonjour advertisement while bound, since W2.3
  `acceptNext()` reuses the running listener; its cost over AWDL is a device-trial question
  ([EFFICIENCY.md · Device checks](EFFICIENCY.md#device-checks)). `NWPathMonitor` already stops
  on its first answer or after 1 s.

### 4 · BLE flow and adapters (AJ)

- The adapters' flow plumbing (pump, sealed-grant staging, receive path, credit negotiation) exists
  once, in `BLELinkCore`; each adapter supplies only `isLinkOpen`, `canWrite` and `write(_:on:)`.
  AJ wrote it as a protocol extension; BC made it the `NSObject` base class, which removed the
  witness-table access and the forwarders.
- Deliberate difference: the second link check in the central's pump also requires the peripheral
  to be `.connected` (`isLinkOpen`), where it checked only `linkReady`. If the radio dropped
  between the checks, the old code wrote to a disconnected peripheral (a no-op); the new code stops.
- `reportingFailure` returns nil for any error that is not `BLEFlowError`. `BLEFlowEndpoint` throws
  only `BLEFlowError`, so this is unreachable; before, `negotiateCredit` would have pumped after
  such an error.
- `BLEFlowEndpoint` internals share `applyGrant(_:sealed:)`, `raiseCredit(to:)`, `grantDue(in:)`,
  `failing(_:)` and `checkDataMessage`; every throw site keeps its case and check order. Wire bytes
  and hot-path copies are unchanged ([EFFICIENCY.md · Data path](EFFICIENCY.md#data-path)).

### 5 · Apps (AK)

- Shared once in `Topspot/Shared`: `RecordByteStream(link:)`; `forBluetoothSession`, which keeps the
  check that only the stream that was made may write to or close the BLE path, so a mux holding an
  older, detached stream cannot reach a newer session; `SealedBacklog` (same 1 MiB bound, running
  byte count, each controller keeps its own overflow reaction; replaced in B2 by
  `BluetoothDataChannel` in TopspotSecurity); `WakeTimer`;
  `RecoverySettings.forThisBuild`; `BLEFlowTraceGate.recommended` (2 s, T1.4);
  `MuxSession.socksPort` (7890, was written twice; the iPhone still refuses any other port).
- A USB listener start failure on the iPhone now calls `linkFailed(.usb)`, which runs the same
  three steps in the same order.
- Left alone: the Mac's one-shot `DispatchSourceTimer` sampler and the iPhone's repeating `Timer`
  (merging would change one side's timer behaviour); mux attach and resume (the Mac opens and
  answers, the iPhone sends positions first and checks the mux owner); every security check.

### 6 · Trace, report and pairing, second pass (AT)

- `csvFields` walks characters once: a quote right after a closing quote reopens the quoted
  section with a literal quote, which is what the old `""` lookahead did; broken quoting still
  returns nil in the same cases. Every CSV check keeps its order, so a malformed file fails at the
  same line with the same text.
- `fixed` scales by `Double(factor)`; powers of ten up to 10^6 are exact, so results are the same.
- `PairingLedger` fields have defaults and synthesized Codable (open row above).
  `PairingParsing.outcome` holds the offer length check, the small-order checks on both keys
  (gap 6) and the shared-secret check once.
- Left alone: every screening pattern, the CSV refusal of sensitive-looking lines, the 1 %
  reliability rule, the D14 threshold; pairing messages, commitment order, HMAC labels, the
  ledger's clock-rollback rule, lockout escalation; `StatusPresentation`, `ResumeRecord`,
  `ControlMessage`, `PairingFlow`, `PairingMessage`, `DeviceStore`, `KeychainDeviceStore`.

### 7 · Apps, third pass (AW)

- Removed `LocalProxy.bytesUp`, `bytesDown`, `Counters.acceptedConnections` and
  `LifecycleTracer.stop()`/`isRunning` (unread). The gateway's `wire` delivers `.data` without the
  current-link check, as before, and checks once before `.ready`, `.pathRejected` and `.closed`.
  The Mac's demand sample reads `central.flowMetrics` once (above).
- Left alone: `central.stopScanning()` in the Mac's `connectGateway` (reason in
  [EFFICIENCY.md · Radio](EFFICIENCY.md#radio)); one shared byte and rate formatter (the Mac uses
  `ByteCountFormatter` `.decimal` on `UInt64` and rounds; the iPhone `.file` on `Int64` and
  truncates, so merging changes visible text); the pairing code rows (the Mac's `HStack` and the
  iPhone's `List` with "Don't match" destructive differ in layout); `apply`, `arm`, `close`,
  `openData`/`closeData` (one arm per case already; a table would need closures over `self`).

### 8 and 10 · Tests (AV, BB)

- No test removed, renamed or given new inputs. `SplitMix64` replaced `AuthTestRandom`,
  `FuzzRandom`'s core and `SoakRandom` with the same arithmetic, so every seed draws the same
  sequence. One driver-log expectation now names the peer
  (`testDriverRecordsTheLabelAtSessionStartAndTheHeartbeatLoss`), which is stricter.
  `coordinatorOnBluetoothInAuto` accepts whatever proposal is pending; a missing or different
  proposal still fails the caller's `.online(.bluetooth)` assertion.
- Left alone: `AdversaryRandom` (security target cannot see the core target's Support file); the
  trace fixtures of TraceAnalysisTests and TraceReportTests (they differ by one event); gateway
  and ControlPlane bring-ups and the PowerTests `post` closures (a helper costs what it saves).

### 9 · D1 control connection deadline (AU)

- Behaviour change on purpose (D29): `ControlDeadlines.connect` (30 s, clamped to 1...120 s)
  bounds an attempt from `.connectControl` to `.controlConnected`; a miss disconnects (the Mac's
  `ControlCentral.disconnect()` also stops the scan) and is handled as a radio loss: one attempt of
  the recovery budget, grace still from the first loss (D19), `offline(.controlLost)` once the
  budget is spent, covered by the one coalesced wake (D26). A Connect for the same iPhone now
  restarts a session that gave up (`offline(.controlLost)` or `.gatewayStopped`); it used to do
  nothing although the menu offers it.
- `connect(_:now:)` is the one place an attempt starts, so every attempt gets its deadline.
  Tests: new `ConnectDeadlineTests` and a soak fault (`unansweredConnections`); the effect lists of
  four test files now include the attempt's wake.

### 11 · Core pass four (BA)

- `TopspotJSON` (internal): one sorted-keys encoder and one decoder for `ControlCodec`,
  `ResumeRecord`, `RouteJournal` and, since BE, trace export and report screening. Same settings,
  so bytes and accepted inputs are unchanged. `PairingLedger` keeps its own encoder (other module).
- `GatewayMachine.controlUp`'s `didSet` does what followed every assignment (`authenticated =
  false`, forget client features, demand series and last pong, reset deadlines).
- Left alone: `PeerCandidates` keeps eager `filter` where the closure reads `configuration` or
  `isEligible` (a lazy filter's escaping closure cannot capture `self` in a mutating method);
  hand-written Codable and every validation range.

### 12 · Network and BLE adapters, two app fixes (BC)

- Behaviour change (defect): a Mac pairing `.store` whose `store.addPaired` throws now sends
  `.abort` and ends with "Pairing could not be saved on this Mac. Nothing was paired.", leaving the
  phone list, selection and driver as they were. The iPhone may already have saved the Mac; it then
  lists a Mac that cannot connect until paired again or removed, as in the reverse case.
- Behaviour change (defect): the iPhone's `GatewayView.rate` shows zero for a non-finite rate or
  one at or above 10^18 B/s instead of trapping in `Int64(_:)`; finite rates show as before.
- `HandshakeListener` and `BLELinkCore` became base classes (passes 3 and 4). Wire bytes and order
  are unchanged; N1 to N3 are in [EFFICIENCY.md · Network adapters](EFFICIENCY.md#network-adapters).

### 13 · Trace, report and driver, third pass (BE)

- `TraceRecorder` is a ring: a full recorder overwrites the oldest slot instead of
  `removeFirst()` shifting 4096 entries per event; `all` returns oldest first and `dropped` counts
  as before. The cost moves to each read of `all` after the recorder filled (export and the
  iPhone's diagnostics count).
- `pool` and `summaryMarkdown` walk trials once; sums add in the same trial order, so
  floating-point totals are the same. `analyze`'s `UsageProblem` folded into `InputError` with the
  same message; `usage` is a `static let`.
- `SessionDriver.post` reads `heartbeatLosses`, `dataSetupTimeouts`, `connectTimeouts`,
  `authenticationTimeouts` and `proposalTimeouts` by name.
