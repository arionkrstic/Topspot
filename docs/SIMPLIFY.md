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

# State-machine simplification pass · P2.3

Round 2, 2026-12-19, Claude worker AI. Scope: the session and gateway machines, the transport
coordinator and policy, the demand meters, heartbeat, backoff, session driver, control
messages, resume record, status presentation, Live Activity throttle, keep-awake policy and
route journal in TopspotCore. Goal: fewer lines and one place per rule, with identical effects,
effect order, wake times, status values, encoded bytes and trace events for every input. No test
file was changed. Nothing here was compiled or run: the host has no Swift toolchain. The
integrator must run `swift build` and `swift test` in `Packages/TopspotCore` before relying on it.

## Line counts

Counted with `wc -l`, before against `HEAD`.

| File | Before | After |
|---|---|---|
| SessionMachine.swift | 878 | 851 |
| GatewayMachine.swift | 401 | 387 |
| TransportCoordinator.swift | 282 | 271 |
| TransportPolicy.swift | 153 | 145 |
| DemandMeter.swift | 390 | 373 |
| Heartbeat.swift | 125 | 120 |
| SessionDriver.swift | 223 | 217 |
| KeepAwakePolicy.swift | 34 | 33 |
| RouteJournal.swift | 462 | 453 |
| 6 other in-scope sources (unchanged) | 735 | 735 |
| **Sources in scope** | **3683** | **3585** (−98) |

The unchanged sources are GatewayDemand, Backoff, ControlMessage, ResumeRecord,
StatusPresentation and ActivityThrottle.

## What changed and why it is behaviour-identical

- **One fallback path in `SessionMachine`.** A rejected proposal, an unanswered proposal (D1.6),
  and a candidate that failed or missed its setup deadline (D1.5) each had their own copy of
  "mark the transport failed, keep a working path the mode allows, else propose the next allowed
  transport, else retire a disallowed working path". They now share `replaceFailed`, which
  returns nil when nothing was proposed. `fallBack` adds the bounded data retry for the setup
  failure and the unanswered proposal; the rejection sets `peerRejectedMode` instead, as before.
  Two former branches differ only in calls that are no-ops in that state: with no working path,
  `retireDisallowedActive` returns nothing and changes nothing, and after a successful proposal
  `scheduleDataRetry` returns at its guard because a proposal is pending. So the effects, their
  order and every state change are the same.
- **`dataIdle`** names "no active path, no candidate, no pending proposal", which was spelled out
  in `nextDeadline`, the USB attachment handler, the tick's data retry, `scheduleDataRetry` and
  the working-path failure (`pendingProposal != nil || candidate != nil` with `active` already
  nil). Pure reads, no side effects.
- **`endNegotiation`** holds the four resets that `teardownAll` and `controlLost` both made
  (authorization, pending proposal, heartbeat, BLE-triggered reconnection). Pure state.
- **Authentication failure and revocation** share one `switch` case; revocation still removes the
  pairing first, for any peer, before the target check.
- **`SessionMachine.status`**: the offline reason is checked before the Bluetooth-off check. Both
  branches returned the offline reason first when one was set, so every status is unchanged.
- **`ControlDeadlines`**: the internal `clamped` helper is inlined into its two accessors. It had
  no other caller.
- **`GatewayMachine.dropClient`** replaces four copies of "close data, disconnect control if up,
  forget the client and its link" (stop, a different client authenticating, revocation, the
  client's goodbye). Where the old code disconnected unconditionally, control was already
  guaranteed up by the handler's guard. On stop the goodbye is decided before the client is
  dropped, so it still goes first. `acceptsClientMessages` and `reportsDemand` name the guards
  that `received`, `demandSampled` and `recommendedSampleInterval` repeated; every check is kept.
- **`TransportPolicy`**: the stored `promotionBlockedUntil` and its public read-only mirror
  `promotionRetryNotBefore` are one `public private(set)` property. The high and low demand run
  timers are written as one expression each (`run ? (since ?? now) : nil`), same values.
- **`TransportCoordinator`**: the demotion backoff is one expression; `DemandStep` uses its
  synthesized initializer.
- **`SessionDriver`**: the private `recommendation` and its public mirror are one property; the
  one-line private `handle` wrapper is inlined into its two callers, and its ordering note moved
  to `perform`.
- **`DemandMeter`**: the end of a sample uses `clearWindow()` instead of a copy of it.
  `DemandMeasurement` uses its synthesized initializer.
- **`ControlHeartbeat.init`, `start`** and **`KeepAwakePolicy.decide`**: equivalent shorter forms.
- **`RouteJournal`**: `JournalEntry` uses its synthesized initializer and the unused
  `ObservedNetworkState.value(for:)` is gone (the planner reads `values[target]`).

## API changes for the integrator

- Removed public memberwise initializers with no callers outside their own file:
  `DemandMeasurement`, `DemandStep`, `JournalEntry`. Removed `ObservedNetworkState.value(for:)`
  (no callers). If outside code needs them, restore them; nothing else depends on them.
- `TransportPolicy.promotionRetryNotBefore` and `SessionDriver.lastRecommendation` are now stored
  `public private(set)` properties instead of computed ones: same type, same reads.
- `ControlDeadlines.clamped` (internal) removed.

## Left alone on purpose

- **`DemandMeter.record`** keeps the two counter deltas in separate statements: `delta` mutates
  the meter, and folding it into `windowUp &+= delta(...)` would risk an overlapping-access error
  that cannot be checked without a compiler.
- **`GatewayDemand`, `Backoff`, `ControlMessage`, `ResumeRecord`, `StatusPresentation`,
  `ActivityThrottle`**: no duplication worth a helper; the hand-written Codable keeps the wire
  format (see round 1).
- **`RouteJournal.setPolicy`** has no caller yet, but it is the only way to change the failure
  policy of an existing journal, which the fail-closed opt-in will need. Kept.
- **The `expire…` deadline handlers and `heartbeatTick`** keep their own guards (some repeat the
  tick's), because they are the protective checks for each deadline.
- **Safety and rationale comments** were kept. Only comments on code that moved were reworded.

## P2.3 · Network-link simplification

Round 2, 2026-12-19, worker AL. Scope: `TopspotNetwork/PeerWiFiLink.swift` (Apple-only, never
compiled), `TopspotCore/PeerCandidates.swift` and `TopspotCore/PathClassifier.swift`. No test file
was touched. Nothing was compiled or run here: the host has no Swift toolchain. The integrator must
run `swift build` and `swift test` in `Packages/TopspotCore` (Linux covers PeerCandidates and
PathClassifier) and the first Xcode build must cover TopspotNetwork.

| File | Before | After |
|---|---|---|
| TopspotNetwork/PeerWiFiLink.swift | 773 | 743 |
| TopspotCore/PeerCandidates.swift | 294 | 280 |
| TopspotCore/PathClassifier.swift | 76 | 74 |
| **Total** | **1143** | **1097** (−46) |

The line saving in PeerWiFiLink.swift is small because the two public listeners now forward
their callbacks to a shared core. The gain is that the pending-handshake rule exists once
instead of three times.

### What changed

- **`PendingLinks<Key>` (new, internal).** Holds bound-handshake attempts in flight, keyed by the
  owner, and turns `SecureConnection` events into one end per attempt: `.ready`, or
  `.failed(PeerCandidateFailure, ObservedPath?)` for a rejected path, a close (through
  `PeerCandidateFailure(closedWith:)`) or an optional per-attempt timeout. Reports are accepted
  only while that exact link is still held (`links[key] === link`), so a cancelled, timed-out or
  replaced attempt reports nothing. Used by both listeners and the dialer.
- **`HandshakeListener` (new, internal).** The W1.2/S1.4 listener rule that `USBDataListener` and
  `PeerWiFiListener` each had a copy of: generation counter, `stop`, `acceptNext`, up to
  `maximumPending` attempts, each cancelled after `handshakeTimeout`, first ready binds, all
  others cancelled, new connections refused while bound or full, listener failures to
  `onFailure`. The public classes keep their names, constants, callbacks and `start`/`stop`
  signatures and forward to it. `PeerWiFiListener` still creates its SecureConnections with the
  10 s default ready timeout and `USBDataListener` with 5 s, as before.
- **`PeerWiFiDialer`** uses `PendingLinks<Target>` (no timeout: `PeerCandidates` still decides
  abandonment). Its two "report exhausted, stop, call back" copies became `exhaust(_:)`, and the
  two per-result append branches became one mapping. On `.ready` it no longer calls
  `candidates.succeeded` just before `stop()` set `candidates` to nil; `stop()` cancels the other
  attempts as the explicit loop did.
- **`SecureConnection`.** `start()` and `adoptOpenConnection()` share one `.failed`/`.cancelled`
  handler; the path check moved to `pathReady()`, called only for `.ready` after `start()`.
  `close` and the cancelled branch share `ended(_:)` (disarm the deadline, report `.closed`, drop
  `onEvent`).
- **One TCP parameter builder** (`tcpParameters(keepaliveIdle:)`) for the peer link (keepalive
  10 s) and the USB loopback listener (no keepalive), both no TLS and no Nagle delay.
- **Removed dead code:** `USBDataListener.start(port:)` and `onConnection`, the pre-S1.4 path that
  handed raw, unauthenticated loopback connections to the app. No Topspot app or test used it
  (`GatewayController` arms USB with `start(port:makeSession:)`). docs/LINKS.md (USB section) and
  docs/SECURITY.md (gap 8) still say this path "is kept for compatibility"; those lines need a
  one-line update by whoever owns those files.
- **PeerCandidates.** The private `Outcome` enum is gone; the finished decision (`.bound` or
  `.exhausted`) is stored and returned as is. `update` merges scopes with one lookup and edits
  entries by value. The in-flight count no longer allocates an array per `next` call.
- **PathClassifier.** The interface-prefix chain is one ordered table, checked in the same order
  (`awdl`, `llw`, `anpi`, `bridge`, `ap`, `pdp_ip`, `lo`, `en`); the scope cross-check is one
  `contains`.

### Why behaviour is identical

- Every protective check is still there and still runs in the same place: interface-type and
  per-interface prohibitions, `prohibitExpensivePaths`, `includePeerToPeer`, pinning to the
  advertised peer interface, the path classification and `accepts` check after connect (now in
  `pathReady`), endpoint scope cross-checks, the ready deadline and key confirmation inside
  `SecureConnection`/`SecureStreamSession`, `maximumPending`, per-attempt timeouts, refusal while
  bound or full, and every `PeerCandidates` bound.
- The listeners' old guard on each attempt was "same generation and still pending". `stop()`
  empties the pending map, so "still pending (identical object)" alone rejects every late event
  or timer from an earlier run; links are cancelled (their `onEvent` cleared) before they leave
  the map.
- PeerCandidates and PathClassifier keep their public API; `PeerCandidatesTests` and the
  PathClassifier cases in `TransportPolicyTests` are unchanged and should pass as before.

### Power

- `NWPathMonitor` (`NonPeerInterfaces.read`): already cancelled on its first answer or after 1 s.
  No change; the comment now says so.
- `NWBrowser` (`PeerWiFiDialer`): already stopped when a link binds, on exhaustion and on a local
  fault, and dropped on browser failure. **Fixed:** it also kept browsing after every attempt in
  `PeerCandidateConfiguration.maximumAttempts` was used, while the last attempts were in flight
  (up to `attemptTimeout`, 6 s), although no further advertisement could be dialed. It now stops
  browsing as soon as the attempt budget is spent. Decisions are unchanged: with the budget spent,
  `PeerCandidates` can only abandon, fail or exhaust, none of which depends on new advertisements.
- `PeerWiFiListener` keeps its Bonjour advertisement while a link is bound, by design: W2.3
  `acceptNext()` reuses the running listener without a new registration, and connections that
  arrive while bound are refused at once. Not changed. Whether that advertisement costs measurable
  power while the link is bound over AWDL is a device-trial question for docs/POWER.md.
- Pending-attempt timers are one-shot `asyncAfter` blocks that hold weak references, as before.

### Risks for the first Apple build

- Never compiled. Most likely compiler issues: forwarding computed properties on the public
  listeners, the generic `PendingLinks<Key>` nested `End` enum in closure types, and
  `return connection.cancel()` / `return exhaust(...)` as Void returns.
- `USBDataListener.start(port:)` and `onConnection` are gone: any out-of-tree caller breaks at
  compile time (none in this repository).
- `PeerWiFiListener.start` stays `throws` for source compatibility, although, as before, nothing
  in it throws synchronously (listener creation errors go to `onFailure`).

## P2.3 · BLE flow and adapters

Round 2, 2026-12-19, worker AJ. Scope: `BLEFlow.swift` and `BLEFraming.swift` in TopspotCore;
`ControlCentral.swift`, `ControlPeripheral.swift` and `GATT.swift` in TopspotBluetooth, plus one new
file, `BLELinkCore.swift`. No test file was edited. Nothing was compiled or run: this host has no
Swift toolchain, and TopspotBluetooth (CoreBluetooth) has never been compiled on an Apple SDK. The
integrator must run `swift build` and `swift test` in `Packages/TopspotCore` (Linux covers
BLEFlow and BLEFraming) and build both apps in Xcode (the only compile of TopspotBluetooth).

### Line counts

| File | Before | After |
|---|---|---|
| TopspotCore/BLEFlow.swift | 849 | 828 |
| TopspotCore/BLEFraming.swift | 297 | 293 |
| TopspotBluetooth/ControlCentral.swift | 464 | 361 |
| TopspotBluetooth/ControlPeripheral.swift | 373 | 271 |
| TopspotBluetooth/GATT.swift | 31 | 31 |
| TopspotBluetooth/BLELinkCore.swift (new) | 0 | 168 |
| **Total** | **2014** | **1952** (−62) |

The two adapters went from 837 to 632 lines; with the shared core they total 800. The larger gain is
that the flow plumbing now exists once instead of twice, so a fix to pumping, sealed credit or
receive handling can no longer reach one end and miss the other.

### What moved

- **`BLELinkCore`** (internal, `#if canImport(CoreBluetooth)`) is a class-bound protocol with one
  extension. Each adapter conforms in an extension and supplies only its radio: `isLinkOpen`
  (central: both notifications on and the peripheral connected; peripheral: a client subscribed to
  both characteristics), `canWrite` (central: `canSendWriteWithoutResponse`; peripheral: always
  true, `updateValue` reports a full queue) and `write(_:on:)` (`writeValue` without response, or
  `updateValue`). The extension holds the single copy of: `pump()` and the sealed-grant staging
  before it, data delivery, the receive path (channel-bits check, `flow.receive`, dispatch),
  `send`, `sendSealedControl`, credit negotiation, sealed-grant receipt, the
  "pump, then `onDataSpace`" step after credit or radio readiness, and the per-link flow reset.
  A protocol rather than a helper object means no second owner of the flow, no back reference
  and no new allocation; the flow stays a stored property of each adapter.
- **Adapters.** Every public name and signature is unchanged (`send`, `canQueueControl`,
  `sendSealedControl`, `cancelPendingData`, `cutPendingData`, `discardInboundData`,
  `queuedDataBytes`, `flowMetrics`, `creditMode`, `negotiateCredit`, `receiveSealedCredit`, the
  callbacks, `markClientLossReported`, connect and advertise calls). They are one-line forwarders.
  The full sealed-control contract is written once, on `BLELinkCore.linkSendSealedControl`; the
  forwarders keep a short summary of each rule (no nonce spent without room, a throw after sealing
  loses control, `seal` and `sealCredit` must not call back). The unused stored `queue` property
  was removed from both adapters; the queue is still passed to the CoreBluetooth manager.
- **`BLEFlowEndpoint` internals.** One `applyGrant(_:sealed:)` replaces the two mirrored mode
  switches for plaintext and sealed grants; one `raiseCredit(to:)` replaces three copies of the
  cumulative-limit update; `grantDue(in:)` and `grantCeiling` replace the two copies of the owed-
  grant computation in `stageGrant` and `sealedGrantDue`; `failing(_:)` replaces the
  `fail(x); throw x` pairs; `dropUnreleased()` and `clearReleased()` replace the repeated resets
  in `cancelPendingData`, `cutPendingData`, `commitFragment` and failure; `checkDataMessage`
  replaces the two copies of the empty/too-large data checks; `enqueueApplicationControl` folds
  the envelope helper into its three callers. The public API is unchanged.
- **`BLEFraming`**: the fragment flags are built in one expression and `BLEOutbox.next()` lost a
  branch. Same bytes, same order.

### Why behaviour is identical

- Wire bytes: the fragment layout, the `[0x00][message]` application envelope (still one
  allocation at its final size), the 10-byte grant and the channel bits are produced by the same
  code paths. No bound or limit changed.
- Errors: every throw site keeps its case and its order of checks. A grant that arrives the other
  way than the negotiated mode still throws `plaintextCreditRefused` (plaintext under sealed) or
  `sealedCreditRefused` (sealed under plaintext), and still fails the endpoint; a grant before
  negotiation is still only held, per channel, and applied or refused by `negotiateCredit`.
- Credit: `grantCeiling - advertisedLimit` is the same expression as before, with the same
  evaluation order; a stale owed grant is still cleared; a plaintext grant blocked by a full
  control queue still stays owed; `queueSealedGrant` still checks failure, mode, range, sealed
  length and queue room in that order and fails the endpoint on each.
- Adapters: the pump still checks the link, stages a sealed grant, checks the link again (the app
  may end it from `onProtocolError`), then offers fragments one at a time, checking `canWrite`
  before each peek and committing only after the radio took the write. A refused or unroutable
  fragment still stops the pump without being dropped. The channel-bits mismatch is still
  reported without failing the flow. `negotiateCredit` and `receiveSealedCredit` still pump and
  call `onDataSpace` only on success (and `receiveSealedCredit` only on `.creditGranted`).
  Callbacks run after the flow access ends, as before, so an app callback may re-enter.
- Hot path: no new copy or allocation. Fragments and received values pass as `Data` (copy on
  write, shared). The changes in docs/PERFORMANCE.md (rows 1, 2, 8, 9, 10) are untouched.

### Risks for the first Apple build

- `BLELinkCore` has never been compiled. Most likely snags: the double-optional patterns
  (`case .control(let message)??`) on `reportingFailure`'s `BLEFlowInbound??` result; implicit
  `self` in the non-escaping closures passed to `pumping` and `reportingFailure`; and conformance
  of a public `NSObject` subclass to an internal protocol through internal `flow`, `clock`,
  `isLinkOpen`, `canWrite` and `write(_:on:)` members.
- One deliberate difference: the second link check in the central's pump now also requires the
  peripheral to be `.connected` (`isLinkOpen`), where it used to check only `linkReady`. Between
  the two checks only `sealCredit` and `onProtocolError` run; if the radio link dropped there,
  the old code would have written to a disconnected peripheral (a no-op), the new code stops.
- `reportingFailure` returns nil for any non-`BLEFlowError` error. `BLEFlowEndpoint` throws only
  `BLEFlowError`, so this is unreachable; before, `negotiateCredit` would have gone on to pump
  after such an error.
- The flow is reached through a `{ get set }` protocol requirement. In release builds the
  extension is specialised for each adapter; in an unoptimised build it goes through the witness
  table with an in-place modify accessor, which is slower but copies nothing.
- Exclusivity: `sealCredit`, `seal` and every app callback still run outside any access to
  `flow`. If a debug build reports an exclusivity violation, look first at a callback that now
  runs inside a `pumping` or `reportingFailure` closure: none should.
- Rollback: restore the five files from the commit before P2.3 and delete `BLELinkCore.swift`.

## P2.3 · App simplification (Mac client and iPhone gateway)

Round 2, 2026-12-19, worker AK. Scope: Swift under `Topspot/` (macOS, iOS, Shared, Activity,
Widgets). Goal: one copy of each piece of plumbing the two controllers share, fewer lines, the same
behaviour. Nothing was compiled: the host has no Swift toolchain or Apple SDK, and these apps have
never been built. The integrator must run the first Xcode build before relying on any of it.

### Line counts

Counted with `wc -l`.

| File | Before | After |
|---|---|---|
| macOS/ClientController.swift | 962 | 921 |
| iOS/GatewayController.swift | 1071 | 1020 |
| Shared/RecordByteStream.swift | 106 | 136 |
| Shared/SessionSupport.swift (new) | 0 | 64 |
| Shared/ResumeBridge.swift | 18 | 22 |
| iOS/DeviceConditions.swift | 73 | 60 |
| iOS/LifecycleTracer.swift | 98 | 99 |
| iOS/GatewayActivity.swift | 88 | 91 |
| iOS/GatewayView.swift | 281 | 276 |
| macOS/LocalProxy.swift | 111 | 110 |
| macOS/USBLink.swift | 328 | 327 |
| 7 other files (unchanged) | 397 | 397 |
| **Total under Topspot/** | **3533** | **3523** (−10) |

The two controllers lost 92 lines between them. Most of that went into shared helpers, each now
written once, so the total falls by only 10.

### What moved (before → after call sites)

- **`RecordByteStream(link:)`** (Shared). Before, three copies of the same `sendRecord`/`closeLink`
  closures: Client `openData(.peerWiFi)` in `listener.onBound`, Client `openData(.usb)` and Gateway
  `wire(_:kind:)`. After, all three call `RecordByteStream(link: link)`. It is the same code: a
  weak link, writes and the close on the main queue, and a write is refused once the link is gone.
- **`RecordByteStream.forBluetoothSession(owner:current:send:close:)`** (Shared). Before, Client
  `openData(.bluetooth)` and Gateway `arm(.bluetooth)` each built a stream with a `weak var made`
  and checked `streams[.bluetooth] === made` before every write or close. After, both use this
  helper. The guard is kept: only the stream that was made may write to or close the BLE path, so a
  mux still holding an older, detached stream cannot reach a newer session. Only the close action
  differs: `closeData(.bluetooth)` on the Mac, `linkFailed(.bluetooth)` on the iPhone. The owner
  is captured weakly, as `self` was before.
- **`SealedBacklog`** (Shared). Before, each controller had its own `bluetoothBacklog: [Data]` with
  `bluetoothBacklogLimit = 1 << 20` and `queueBluetooth`/`drainBluetooth`, and re-summed it with
  `reduce` on every append and every demand sample. After, there is one bounded queue with
  `append` (false when the bound is passed, which empties it), `drain` and `removeAll`. Each
  controller's `queueBluetooth` keeps its own reaction to overflow: on the Mac,
  `failBluetoothData()` (= `closeData` plus `.dataFailed`), as before; on the iPhone,
  `linkFailed(.bluetooth)`, as before. Power: the byte count is now updated as chunks are added and
  removed, so the 1 s or 4 s demand sample and each append no longer walk the whole queue.
- **`WakeTimer`** (Shared). Before, the Client had `pendingWake` with `schedule(at:_:)`, and the
  Gateway built a `DispatchWorkItem` inline in `apply(.wake)`. After, both use one timer with
  the same rules: one pending item, cancel-and-replace, and fire at `max(0, time − now) + 1 ms`
  on the main queue.
- **`RecoverySettings.forThisBuild`** (Shared). Before, both controllers had the same
  `#if DEBUG` closure. After, `static let recovery = RecoverySettings.forThisBuild` on each side.
  `ClientController.recovery` and `GatewayController.recovery` still exist.
- **`BLEFlowTraceGate.recommended`** (Shared). Before, both controllers had `bleFlowTraceInterval = 2`
  and their own gate. After, there is one 2 s gate value (T1.4, evidence/B2.2-ble-procedure.md).
- **`MuxSession.socksPort`** (Shared, 7890). Before, the mux's SOCKS port was written down twice:
  `LocalProxy.gatewaySOCKSPort` (Mac) and `LocalProxySOCKS.port` (iPhone). After, both sides use
  the one wire constant, and the iPhone still refuses any other port.
- **`ObserverTokens`** (iOS). `DeviceConditions` had its own private `ConditionObservers`, a copy
  of `LifecycleTracer`'s `ObserverTokens`. It now uses `ObserverTokens`, which became internal.
  Observers are still removed in `deinit`.
- **`GatewayActivity.title(_:)`** (iOS). Before, the capitalised transport name was built by
  `GatewayView.title` and inline in `GatewayActivity.content`. After, both use one nonisolated
  static. It sits on `GatewayActivity`, not on the view, so it is not MainActor-isolated.
- **Inside the Client:** `endSession()` holds the four steps that `disconnect()` and
  `startPairing()` share (Disconnect still also retires the mux and stops the proxy and
  keep-awake; Pair does not). Also: `detach(_:)` (in `closeData` and in `dataEvent(.pathRejected/
  .closed)`), `deliver(_:on:)` (in `dataEvent(.data)` and in BLE records), `failBluetoothData()`
  (in link loss, protocol failure, a BLE send error and backlog overflow), `record(_:)` and `now`
  for trace calls, `sendPairing(_:)` and `confirm(_:)` (pairing confirmation steps). When BLE data
  becomes ready, `receivedBluetoothData` now calls `dataEvent(.ready, kind: .bluetooth)`, which
  ran the same two lines.
- **Inside the Gateway:** `linkReady(_:path:)` replaces three copies of "trace the accepted path,
  trace ready, `.dataLinkBound`, start the mux if active" (`adopt`, `wire(.ready)`, BLE
  established). `closeAndReport(_:)` = `close` + `.dataLinkClosed`, in `onClientGone`,
  `endClientSession`, `dropControl` and `linkFailed`. A USB listener start failure now calls
  `linkFailed(.usb)`, which runs the same three steps in the same order. `allowedKeys(excluding:)`
  holds the "stored and still paired in the machine" key rule that `beginControlSession` and
  `revoke` share. `startSampler(every:)` replaces the two copies of the repeating `Timer` setup.
  Its tolerance is still 0.25 s at 1 s and 0.5 s above 1 s. `deliver(_:on:)`, `sendPairing(_:)`
  and `confirm(_:)` work as on the Mac.
- **`RecordByteStream`** internals: the "lock, change, drain, unlock, run ready reads" sequence
  was written four times and is now one private `update(_:)`. When `terminate` is called on a
  stream that has already finished, it still runs no callback. It now also drains once more, which
  readies nothing, because no read is left waiting once a stream has finished.
- `USBLink.Attachment.note` merges two `nil` cases.

### Unchanged on purpose

- The Mac's sampler is still a one-shot `DispatchSourceTimer` with 50/250 ms leeway, rescheduled at
  `driver.recommendedSampleInterval`. The iPhone's is still a repeating `Timer` in `.common` mode,
  rebuilt when `gateway.recommendedSampleInterval` changes. Merging them would change one side's
  timer behaviour.
- Mux attach and resume differ on purpose: the Mac opens and answers, while the iPhone sends its
  positions first and checks the mux owner. These stay in each controller.
- Every security check is untouched: authentication gating, `controlProven`, client ownership of
  the mux, key confirmation, revocation through `replaceAllowedKeys`, the sealed-control room check
  before sealing, quarantine and quiet loss. Every trace event, user-visible string and safety
  comment is kept.

### Risks for the first Xcode build

- Never compiled. The likeliest compiler questions are:
  - generic inference in `forBluetoothSession` (`owner: self` with `{ $0.streams[.bluetooth] }` and
    calls to private methods from those closures);
  - the closure-typed local `whileCurrent: (@escaping (Owner) -> Void) -> Void` with `[weak owner]`
    on a generic `AnyObject`;
  - implicit `self` (`now`, `central`, `peripheral`, `pending`) inside non-escaping closures passed
    to `confirm`, `drain` and `update`;
  - static stored properties in extensions of TopspotCore types (`RecoverySettings`,
    `BLEFlowTraceGate`).
- `Topspot/Shared/RecordByteStream.swift` now imports TopspotNetwork. Both app targets already link
  it. The widget target does not compile Shared.
- Reentrancy: `SealedBacklog.drain` keeps the old loop shape (it reads the head, calls `write`,
  then removes). If a BLE adapter ever called `onDataSpace` synchronously from inside `send`, the
  old code would already misbehave, and so would this. Neither adapter does so today, as far as
  can be read.
- Other workers changed TopspotCore, TopspotBluetooth and TopspotNetwork internals at the same
  time. This pass calls only public names, and they were checked against the tree as it stood when
  this pass was written (send, flowMetrics, credit, cut/cancel/discard data, sendSealedControl,
  canQueueControl, markClientLossReported, BLEFlowTraceGate(interval:), RecoverySettings debug
  setting, SecureConnection send/close/acceptedPath).

## P2.3 · Trace, report and pairing, second pass

2026-12-19, worker AT. Scope: the trace, report, recovery, transport, status, resume, control
message and pairing sources listed below, and `topspot-trace`. No test file was changed. The goal
was fewer lines with byte-identical trace text, Markdown, CSV headers and rows, usage and error
text, and wire or stored encodings. Nothing was compiled or run: the host has no Swift toolchain.

### Line counts

Counted with `wc -l` against the tree before this pass.

| File | Before | After |
|---|---|---|
| TopspotCore/TraceReport.swift | 1232 | 1093 |
| TopspotCore/TraceAnalysis.swift | 689 | 660 |
| TopspotCore/Trace.swift | 317 | 313 |
| TopspotCore/RecoveryExperiment.swift | 198 | 190 |
| TopspotCore/RecoverySettings.swift | 250 | 248 |
| TopspotCore/Transport.swift | 75 | 64 |
| topspot-trace/main.swift | 39 | 32 |
| TopspotSecurity/PairingLedger.swift | 155 | 150 |
| TopspotSecurity/Pairing.swift | 169 | 169 |
| 7 other in-scope sources (unchanged) | 825 | 825 |
| **Sources in scope** | **3949** | **3744** (−205) |

Unchanged: StatusPresentation, ResumeRecord, ControlMessage, PairingFlow, PairingMessage,
DeviceStore and KeychainDeviceStore. Each is already one switch or one guard per rule, and
KeychainDeviceStore has never been compiled on an Apple SDK.

### What changed

- **Report tables as data.** The 14 rows of the BLE flow table are one list of (label, value)
  pairs mapped through one row format, instead of 14 `append` calls. `flowCSV` builds each `side`
  and `run` row as one 22-field literal, and `csv` takes the four line counts from a new internal
  `LineCounts.fields`. Run rates and `a / b` pairs share `rate` and `pair` between the Markdown
  and the CSV, with `n/a` and the empty field still chosen at each call site.
- **Markdown builders** (`markdown`, `flowMarkdown`, `summaryMarkdown`) gather consecutive lines
  into single `out += [...]` lists. The Mac and iPhone refusal notes, the two pooled-row label
  prefixes and the reliability sides are each built once from a small list.
- **CSV reading.** `FieldReader` has one generic `parse(column, problem, reader)` and `label` (for
  `unspecified`) in place of separate variant, lifecycle, offset-source and decimal readers, and
  `lineCounts(_:)` reads both sets of four counts. `parseCSV` keeps the trial row as a
  `TrialRecord` plus its stated counts, and one local `fail` names the line. Every check and its
  order is unchanged, so each malformed file still fails at the same line with the same text.
- **`csvFields`** walks characters once. A quote right after a closing quote reopens the quoted
  section with a literal quote, which is exactly what the old lookahead for `""` did: the old
  parser could never see a quote right after a closing one, because it had already taken it as
  an escape. Broken quoting still returns nil in the same cases.
- **`topspot-trace analyze` options.** Option scanning and value checks throw a fixed-text usage
  problem that one `catch` turns into the same usage error. `--offset`, `--end`, `--variant`,
  `--lifecycle` and `--format` go through one local `option` reader, in the same order as before,
  and `--format` picks its writer from a table. Read errors, the data error and the two warnings
  are unchanged text. `failure(_:_:)` builds every error result.
- **`OffsetSource(token:)`** matches against the tokens of every source, so it accepts exactly what
  `token` writes.
- **`fixed`** scales by `Double(factor)`: the powers of ten up to 10^6 are exact, so the product is
  the same as the old repeated multiplication. Zero padding is one `String(repeating:)`.
- **Trace analysis.** The outage pass shares one `closeOutage` for recovered and stopped outages;
  the earliest-failure scan, its layer verdict, first data after recovery and `isDataEvent` are
  each one expression with the same results, including `unknown` with no indicator and
  `ambiguous` for several layers at the earliest time.
- **Recovery experiment.** `changedVariables` and `token` read one ordered list of (variable,
  token part), so the five switches are listed once. `matrix` and `overnight` are single
  `flatMap`s with the same trial order. `RecoverySettings` decodes the heartbeat through one
  guard that still refuses any interval that is not a trial value.
- **Smaller items.** `TransportResolver.choose` is four guards with the same check order.
  `BLEFlowTraceGate` sets its three fields in one assignment. `PairingLedger` gives its fields
  default values, so `init()` is empty; synthesized Codable still decodes every field, so a saved
  ledger with a missing key is still corrupt and fails safe. The initiator and responder share
  `PairingParsing.outcome`, which keeps the offer length check, the small-order checks on both
  keys (gap 6) and the shared-secret check in one place. Simple enums list their cases on one
  line in the same order, so `allCases` is unchanged. `topspot-trace/main.swift` writes its two
  streams in one loop.

### Unchanged on purpose

- Every screening pattern, the safe-kind and safe-value checks, the CSV refusal of
  sensitive-looking lines, the 1 % reliability rule, the D14 threshold and every Markdown, CSV and
  usage string.
- Pairing messages, the commitment order, the HMAC labels, the ledger's clock-rollback rule,
  lockout escalation and fail-safe decoding.
- Public initializers that tests or apps call.

### Risks for the first build

- Never compiled. Places most likely to need a small fix: the array of (label, closure) pairs in
  `flowMarkdown`; generic `parse`/`label`/`option` taking failable initializers as functions
  (`OffsetSource.init(token:)`, `Lifecycle.init(rawValue:)`); `try` at the start of ternaries
  (`try cond ? nil : reader.lineCounts(14)`); tuple assignments such as
  `(inQuotes, afterClosingQuote) = (false, true)`; the `[String: (Trial) -> String]` writer table
  holding static methods; `TransportKind.allCases.map(OffsetSource.estimated)`.
- The ledger relies on synthesized `Decodable` decoding `var` fields that have default values. It
  does, but `PairingLedgerTests` should confirm that a ledger missing `failures` or `lockoutCount`
  still fails safe.
