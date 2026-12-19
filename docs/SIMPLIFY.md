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

## P2.3 · App third pass (Mac client and iPhone gateway)

Round 3, 2026-12-19, worker AW. Scope: Swift under `Topspot/`. Goal: fewer lines with the same
behaviour, and no extra power use. Nothing was compiled: the host has no Swift toolchain or Apple
SDK, and these apps have never been built.

### Line counts

Counted with `wc -l` at the start and end of this pass.

| File | Before | After |
|---|---|---|
| macOS/ClientController.swift | 933 | 896 |
| iOS/GatewayController.swift | 1060 | 1043 |
| macOS/USBLink.swift | 327 | 309 |
| macOS/LocalProxy.swift | 110 | 96 |
| iOS/LifecycleTracer.swift | 99 | 85 |
| Shared/RecordByteStream.swift | 136 | 130 |
| iOS/GatewayView.swift | 298 | 293 |
| Shared/SessionSupport.swift | 86 | 93 |
| 10 other files (unchanged) | 621 | 621 |
| **Total under Topspot/** | **3670** | **3566** (−104) |

### What changed

- **Mac client.** `received` hands data-channel and pairing bytes off with early returns, as the
  gateway already did. One new `loseControl()` (disconnect, then post `.controlLost`) replaces the
  same two lines in `authenticate` (handshake message not queued) and in the failed-handshake
  denial path, in the same order. `controlProtocolFailed`, `revoke` (a `try?` guard with the same
  message), `sampleDemand`, `openData`, `resume` and `authenticate` use single-line guards that
  return the same call. `sendBluetoothData` and `receivedBluetoothData` use `try?` guards: in both,
  the only throwing call is the one guarded, so the catch path is the same; the session is still
  stored before `queueBluetooth`, so an overflow close is never undone. `makeDriver` calls the
  `SessionMachine<SystemRandomSource>` and `SessionDriver` initializers with their default policy.
- **Mac demand sample (power).** `sampleDemand` reads `central.flowMetrics` once for the trace
  sample and the queue figures, instead of twice. No state changes between the two old reads; the
  queue age is taken a few microseconds earlier.
- **Gateway.** Data-link events (`wire`) deliver `.data` first, then check once that the event is
  from the current link before `.ready`, `.pathRejected` or `.closed`, which each checked it
  before. `.data` is still delivered without that check, as before. BLE data send and receive use
  the same `try?` guards as the Mac (the record loop still stops once `bleData` is gone).
  `refreshPairingLock` uses `assignIfChanged`. The reveal guard is one line. The comments in
  `revoke` are merged; the T1.4 comment and the gap 7 reason stay.
- **`LiveValue.update(_:)`** (Shared): changes a copy and publishes once if it differs. Used where
  a single traffic field was reset (Mac `statusChanged`, gateway `followClient`).
- **USBLink.** `Failure` cases on one line (same order and payloads); `refreshAttachment` is one
  expression with the same mapping (unreachable → unavailable, 0 → none, 1 → one, else several);
  `open` checks the iPhone count with two guards and the same two failures.
- **LocalProxy.** `NSLock.withLock`, as PassthroughCore already uses on the same platforms.
  Removed `bytesUp`, `bytesDown` and `Counters.acceptedConnections`: nothing in the repository read
  them, so each accepted connection now does one fewer counter write.
- **LifecycleTracer.** Removed the unused `stop()` and `isRunning`; `start()` still refuses a
  second start. `ObserverTokens.deinit` calls `removeAll()`.
- **RecordByteStream.** `withLock` for `onTerminated`; `send` decides refusal in one expression
  (an empty or nil chunk is still never sent and still completes with nil); `cancel` sets both
  flags in one tuple assignment.
- **GatewayView.** The "Mac" row maps `activeClient` through `label` in place of `clientText`.

### Looked at and left alone

- **`central.stopScanning()` in the Mac's `connectGateway`.** `ControlCentral.connect(_:)` does stop
  the scan (P2.4), but only after `retrievePeripherals` finds the peripheral; if it does not, it
  returns before stopping. With the extra call gone, that case would leave the radio scanning
  while `gatewayDevice` is set and every discovery is ignored, until the control deadline. A just
  discovered peripheral should always be retrievable, but the call is one line and keeps the radio
  idle in that case, so it stays.
- **One shared byte and rate formatter.** The two apps do not format the same way. The Mac uses
  `ByteCountFormatter` `.decimal` on `UInt64`, rounds rates and shows `0 B/s` for zero, negative or
  non-finite rates. The iPhone uses `.file` on `Int64` and truncates rates with
  `Int64(max(0, rate))`. Merging them would change visible text at some values, so each stays.
  Durations (`h:mm:ss`) and wait texts are each used by one app only.
- **Pairing code rows.** The Mac shows both buttons in an `HStack`; the iPhone lists them in a
  `List` section with "Don't match" marked destructive. A shared view would change one layout.
- `apply(_:)` effects, `arm(_:)` and `close(_:)` arms, `openData`/`closeData` and pairing
  dispatch were already one arm per case with no repeated bodies; a table would need closures
  over `self` and would not be shorter. Every security check, trace event, user-visible string,
  timer, leeway and tolerance is unchanged.

### Risks for the first Xcode build

- Never compiled. Most likely to need a small fix:
  - `completion(refused ? DataLinkClosed() : nil)` in `RecordByteStream.send` (ternary joined to
    `Error?` from the argument type; add `as Error` if the compiler asks);
  - `update { (cancelled, finished) = (true, true) }` (tuple assignment through implicit `self`
    in a non-escaping closure);
  - the nested ternary in `USBLink.refreshAttachment` (`.none` resolves against the annotated
    non-optional `Attachment`);
  - `gateway.activeClient.map(Self.label)` (a static method used as a function inside a view);
  - `SessionMachine<SystemRandomSource>(pairedPeers:localTransports:configuration:)` relies on the
    public constrained extension initializer in SessionMachine.swift;
  - `NSLock.withLock` returning a value from a closure in a computed property.
- `guard (try? session.send(bytes)) != nil` and `guard (try? store.revoke(phone)) != nil` compare
  `Void?` with nil; the gateway already used the second form.
- Found, not changed: the Mac's pairing `perform(.store)` ignores a failed `store.addPaired` and
  still shows "Paired.", while the iPhone aborts and says nothing was paired. The iPhone's
  `GatewayView.rate` would trap on a non-finite rate, where the Mac shows `0 B/s`. Both are
  behaviour changes for a later, reviewed pass.

## P2.3 · Test consolidation (worker AV)

Shared test fixtures move into one support file per test target. Every test method keeps its name,
inputs and assertions. Not compiled: written on Linux with no Swift toolchain, so the first
`swift test` run is the check.

### Line counts

Owned files only. Nine files belong to another worker and are left out: SessionMachine,
ControlDeadline, CandidateDeadline, Power, RecoverySettings, WorkloadReplay, Soak, Adversarial and
ControlPlaneSimulation.

| Target | Lines before | Lines after | `func test` before | after |
| --- | --- | --- | --- | --- |
| TopspotCoreTests (owned) | 6,052 | 5,997 | 252 | 252 |
| TopspotSecurityTests (owned) | 1,522 | 1,516 | 84 | 84 |
| All test files | 13,385 | 13,324 | 503 | 503 |

| File | Before | After |
| --- | --- | --- |
| TopspotCoreTests/Support.swift | 53 | 120 |
| BLEFlowAuthTests | 693 | 678 |
| BLEFlowRoomTests | 411 | 391 |
| BLEFlowTests | 390 | 361 |
| BLEFramingTests | 191 | 187 |
| DemandMeterTests | 354 | 347 |
| FuzzTests | 434 | 414 |
| GatewayMachineTests | 245 | 243 |
| SessionDriverTests | 442 | 431 |
| TraceAnalysisTests | 441 | 428 |
| TraceFlowTests | 182 | 181 |
| TopspotSecurityTests/Support.swift (new) | 0 | 23 |
| KeyConfirmationTests | 413 | 389 |
| NoiseTests | 329 | 325 |
| SecureStreamSessionTests | 100 | 99 |

### What moved

- **TopspotCoreTests/Support.swift** now holds these shared helpers:
  - `SplitMix64` replaces `AuthTestRandom` (BLEFlowAuthTests) and the core of `FuzzRandom`
    (FuzzTests). `next` and `below` are the same arithmetic, so every seeded input is unchanged.
    FuzzTests keeps its extra draws (`chance`, `byte`, `bytes`, `pick`, `mutate`) in a private
    extension and draws them in the same order as before.
  - `patternBytes(_:seed:step:offset:seedStep:)` replaces `payload` in BLEFlowTests and
    BLEFramingTests and `pattern` in BLEFlowAuthTests. All three used the same 31/7/13 formula, and
    a zero seed adds nothing. BLEFlowRoomTests keeps its own 29/3/17 bytes through a one-line
    `payload` that passes those numbers.
  - `drain(_:into:now:)` was copied word for word in BLEFlowTests and BLEFlowRoomTests. It now
    lives here once.
  - `plaintextPair(_:writeLength:)` and `grantedPlaintextPair(_:)` build the two-endpoint
    plaintext-credit setups in BLEFlowTests, BLEFlowRoomTests, DemandMeterTests, FuzzTests and
    TraceFlowTests. `grantedPlaintextPair` drains the second end to the first, then the first to
    the second, which is the order every replaced call site used.
  - `traceLine` and `traceLines` move here from TraceAnalysisTests with the same text.
- **TopspotSecurityTests/Support.swift** (new) holds these:
  - `repeatedKey(_:)` replaces `confirmationTestKey` (KeyConfirmationTests) and `key`
    (NoiseTests). Both build the same 32-byte key.
  - `framed(_:)` and `unframed(_:)` move here from KeyConfirmationTests.
  - `streamClient(_:to:session:_:)` and `streamGateway(_:from:session:armed:)` construct
    `SecureStreamSession`s in SecureStreamSessionTests and KeyConfirmationTests.
- **Local arrange helpers** replace repeated setup inside a single file:
  - SessionDriverTests: `connect(_:authenticate:)` replaces the four-event bring-up.
    `makeCoordinatedDriver` was identical to `makeDriver` apart from its `mode` default, so it
    becomes `makeDriver(..., mode:)`.
  - GatewayMachineTests: `controlUp`, `servingPeerWiFi` and `propose` replace repeated setup.
  - BLEFlowAuthTests: `awaiting()` builds the shared pre-authentication endpoint.
  - DemandMeterTests: `startedMeter(_:)` builds a meter and records its baseline reading.
  - KeyConfirmationTests: `var (a, b) = try (client(), gateway())` builds the client before the
    gateway, as the two separate lines did.

No commented-out code was found in the owned files.

### For the integrator (files this worker did not own)

These files duplicate helpers that now live in Support:

- AdversarialTests: `fixedKey` and `frame` duplicate `repeatedKey` and `framed`. Delete both and
  rename the call sites.
- SoakTests: `SoakRandom` repeats the SplitMix64 arithmetic. A `RandomSource` extension of
  `SplitMix64` that adds `unit`, `nextUnit` and `pick` would replace it.
- RecoverySettingsTests: `RecoveryFake*` repeat the fakes in SessionDriverTests.
- If another worker adds its own support file, check it for top-level names that clash with
  `SplitMix64`, `patternBytes`, `drain`, `plaintextPair`, `grantedPlaintextPair`, `repeatedKey`,
  `framed`, `unframed`, `streamClient` or `streamGateway`.

### Risks for the first build

These spots are the most likely to need a small fix:

- `var (x, y) = try (client(), gateway())`: one `try` covers the whole tuple.
- `var (sender, receiver) = try grantedPlaintextPair(small)`.
- The `private extension SplitMix64` in FuzzTests calls `self.bytes(length)` inside `mutate`.
- `import XCTest` in Support.swift, which `drain` needs for `XCTFail`.

## D1 · Control connection deadline and third state-machine pass

2026-12-19, Claude worker AU. Scope: `SessionMachine.swift` and `BLEFlow.swift` in TopspotCore,
plus tests. Nothing was compiled or run: this host has no Swift toolchain. The integrator must run
`swift build` and `swift test` in `Packages/TopspotCore` before relying on it.

### Line counts

| File | Before | After |
|---|---|---|
| SessionMachine.swift | 851 | 829 (−22, after adding about 30 lines for the connection deadline) |
| BLEFlow.swift | 828 | 813 (−15) |

### Connection deadline (behaviour change, on purpose)

`ControlDeadlines.connect` (default 30 s, clamped to 1...120 s like the other control deadlines)
bounds a control connection attempt from `.connectControl` to `.controlConnected`; a miss emits
`.disconnectControl` (the Mac adapter's `ControlCentral.disconnect()` also stops the scan) and is
handled exactly like a radio loss, so it spends one attempt of the bounded recovery budget, keeps
the grace window running from the first loss (D19) and, once the budget is spent, leaves the
session `offline(.controlLost)`; the deadline is one more term of `nextDeadline`, so the one
coalesced wake (D26) covers it. A Connect for the same iPhone now starts over a session that gave
up (`offline(.controlLost)` or `offline(.gatewayStopped)`), because the Mac menu offers Connect for
that status and it used to do nothing.

### What changed in the compression pass, and why behaviour is identical

- **One expiry for both control waits.** `expireControl` replaces `expireAuthentication` and
  covers the new connection deadline; `dropControl` is the single "disconnect, then the radio-loss
  path" used by both control deadlines and the heartbeat. Same guards (the tick already requires a
  target), same counters, same effects in the same order.
- **`endSession(disconnect:)`** holds what `stop` and authentication failure or revocation both did
  (tear down, forget the target, control down). `stop` still decides the goodbye before teardown
  and still disconnects only if control was up or connecting; failure and revocation still always
  disconnect.
- **`connect(_:now:)`** is the one place an attempt starts (user connect, Bluetooth on, recovery
  tick), so every attempt gets its deadline. `controlConnecting`'s `didSet` clears the deadline, as
  `controlUp` and `candidate` already do for theirs, so `nextDeadline` reads `connectDeadline` and
  `candidateDeadline` directly: each is nil whenever its tick could not act on it.
- The client ignores `settings`, `proposeMode`, `ping`, `gatewayDemand` and `pong` in one case;
  simple enum cases share lines; one-line `case … return` in `apply` and `heartbeatTick`;
  `dataReady` lost an unused `now`; `ControlDeadlines` has a private `clamped` again, now that it
  has three accessors.
- **BLEFlow:** error and credit-mode cases share lines, the held-grant and stall branches are
  shorter. Same values, same order of checks.

### Tests changed

Exact effect lists that now include the attempt's wake: `SessionMachineTests` (Bluetooth on),
`ControlDeadlineTests` (recovery tick), `PowerTests` (request counts 7 and 11, the "no wake while
connecting" test), `RecoverySettingsTests` (both scripts and the heartbeat grace close). New:
`ConnectDeadlineTests`, and a soak fault (`unansweredConnections`) with a check after every step
that no attempt outlives its deadline and that each miss stops the attempt on a tick.

### For the integrator

- `SessionDriver` traces control timeouts by comparing counters; add
  `machine.connectTimeouts` → `.controlTimeout(.connect)` beside the two existing lines (not in
  this worker's files).
- Risks for the first build: the ternary `effects += bluetooth == .poweredOn ? [connect(…)] :
  scheduleRecovery(…)` and `active.map { [SessionEffect.closeData($0)] } ?? []`.

## P2.3 · Test consolidation, round 2 (worker BB)

2026-12-19, Claude worker BB. Scope: every test file under `Packages/TopspotCore/Tests`. No source
file was touched. Nothing was compiled or run: this host has no Swift toolchain. The integrator
must run `swift test` in `Packages/TopspotCore` before relying on it.

### Counts

Counted with `wc -l` over each target's `*.swift` files and `grep -c 'func test'`, before against
`HEAD`.

| Target | Lines before | Lines after | `func test` before | after |
| --- | --- | --- | --- | --- |
| TopspotCoreTests | 10,852 | 10,667 (−185) | 405 | 405 |
| TopspotSecurityTests | 2,706 | 2,695 (−11) | 106 | 106 |
| **All test files** | **13,558** | **13,362 (−196)** | **511** | **511** |

No test was removed or renamed, and no test's inputs changed.

### Leftovers from round 1

- **AdversarialTests**: `fixedKey` and `frame` are gone; the call sites use `repeatedKey` and
  `framed` from TopspotSecurityTests/Support.swift (same 32-byte key, same 2-byte length prefix).
- **SoakTests**: `SoakRandom` is gone. `SplitMix64` (TopspotCoreTests/Support.swift) now conforms
  to `RandomSource` and carries `chance`, `unit`, `nextUnit` and a generic `pick`, copied from
  `SoakRandom` expression for expression: `next` is the same three xor-shift-multiply steps,
  `below` is `next() % bound` (0 for a non-positive bound), `chance(p)` is `below(100) < p`,
  `unit` is `Double(next() >> 11) * 0x1p-53`, `nextUnit` returns `unit()`, and `pick` indexes with
  `below(count)`. Every seed therefore draws the same sequence. FuzzTests dropped its private
  `chance` and `pick(_: [Data])`, which were the same expressions.
- **RecoverySettingsTests**: `RecoveryFake*` are gone; `FakeControl`, `FakeData` and
  `FakeScheduler` move from SessionDriverTests to Support. The shared `FakeControl` logs the peer
  (`"connect phone-A"`), so one assertion in
  `testDriverRecordsTheLabelAtSessionStartAndTheHeartbeatLoss` now expects
  `["connect phone-A", "authenticate phone-A", "disconnect", "connect phone-A"]`. That is the same
  sequence with the peer named, so the check is stricter, not weaker. `FakeData` now logs too; the
  recovery tests never read it.

### Other shared helpers (TopspotCoreTests/Support.swift)

- `wakes(_:)`, `sessionWake(_:)` and `gatewayWake(_:)` replace private copies in
  ControlDeadlineTests (`wakes`), ConnectDeadlineTests (`wakeTimes`) and PowerTests. Three inline
  closures that filtered wake times (SessionMachineTests twice, SoakRegressionTests once) read
  `wakes(effects).filter { $0 < limit }.min()` or `.first(where:)`, the same values.
- `SessionHandling`, a test-only protocol that `SessionMachine` and `TransportCoordinator` adopt
  with their existing `handle(_:now:)`. Its extension holds `bringUpControl(_:now:)` (Bluetooth
  on, connect, control connected; returns the last step's effects) and `establishControl`, which
  moved here from the `SessionMachine` extension unchanged apart from calling `bringUpControl`.
  Nineteen hand-written copies of these sequences on machines and coordinators now call them,
  each with the same events, peer and times; where a test asserted on the control-connected
  effects it now asserts on `bringUpControl`'s result.
- `onlineMachine(mode:local:configuration:cable:)` is `makeMachine`, an optional cable at t = 0,
  `establishControl()` and `acceptPendingAndReady()`: the opening of 30 tests in
  SessionMachineTests, SoakTests, PowerTests and the deadline tests.
- `coordinatorOnBluetoothInAuto(gatewayFeatures:)` replaces the two private `onBluetoothInAuto`
  helpers (TransportCoordinatorTests, ControlDeadlineTests) and one inline copy in
  CandidateDeadlineTests. It is TransportCoordinatorTests' version: it accepts the pending
  proposal if there is one and reports that proposal's transport ready, then asserts
  `.online(.bluetooth)` at the caller's line. The other two force-unwrapped the proposal and
  reported `.bluetooth` ready; with a BLE-only start both are the same, and a missing or different
  proposal still fails the status assertion.
- `TimerQueue<Action>` replaces the identical fake-clock timer lists in SoakWorld and
  CoordinatorRig (earliest time first, ties in scheduling order, same comparison). SoakWorld's
  per-step check reads it through `contains(where:)`.
- `mac` (`PeerID("mac-A")`) replaces six identical private properties.

### Security target

- `SteadyRandom` (always 0.5) moves to TopspotSecurityTests/Support.swift; ControlPlaneSimulation's
  nested `Jitterless`, which was the same, is gone.
- SecureStreamSessionTests' `exchange` pumps both directions through one nested function instead
  of two copied loops, client to gateway first, as before.

### Left alone on purpose

- `AdversaryRandom` repeats SplitMix64, but it lives in the security target, which cannot see the
  core target's Support file. A copy there would save nothing.
- The trace fixtures in TraceAnalysisTests and TraceReportTests differ by one event.
- Gateway bring-ups (three copies of start, connect, authenticate), the PowerTests `post` closures
  and the ControlPlane bring-ups: a helper would cost about as many lines as it saves.

### Risks for the first build

- Retroactive conformances `extension SessionMachine: SessionHandling {}` and
  `extension TransportCoordinator: SessionHandling {}` depend on both keeping
  `mutating func handle(_ event: SessionEvent, now: TimeInterval) -> [SessionEffect]`.
- New module-level names in TopspotCoreTests: `mac`, `wakes`, `sessionWake`, `gatewayWake`,
  `onlineMachine`, `coordinatorOnBluetoothInAuto`, `SessionHandling`, `TimerQueue`, `FakeControl`,
  `FakeData`, `FakeScheduler`. In TopspotSecurityTests: `SteadyRandom`. A new file that declares
  any of these at top level will clash.
- `timers.contains { timer in … }` in SoakWorld infers `TimerQueue.Entry` from
  `contains(where:)`.
- `moved = try pump(&gateway, into: &client, &atClient) || up` in SecureStreamSessionTests.

## P2.3 · Core pass four (worker BA)

2026-12-19, Claude worker BA. Scope: the TopspotCore sources other than SessionMachine, BLEFlow,
SessionDriver, Trace and TraceReport (other workers held those). No test file was changed and no
public or `@testable` symbol was renamed, removed or given a new signature; only private helpers
went. Goal: fewer lines and fewer allocations on per-event paths, with the same effects and effect
order, wake times, encoded bytes, errors and trace text. Nothing was compiled or run: this host has
no Swift toolchain. The integrator must run `swift build` and `swift test` in
`Packages/TopspotCore` before relying on it.

### Line counts

Counted with `wc -l` at the start and end of this pass.

| File | Before | After |
|---|---|---|
| RouteJournal.swift | 453 | 438 |
| DemandMeter.swift | 373 | 358 |
| GatewayMachine.swift | 387 | 374 |
| GatewayDemand.swift | 190 | 179 |
| TransportCoordinator.swift | 271 | 255 |
| TransportPolicy.swift | 145 | 140 |
| PeerCandidates.swift | 280 | 269 |
| BLEFraming.swift | 293 | 266 |
| ControlMessage.swift | 258 | 265 |
| RecoverySettings.swift | 248 | 243 |
| RecoveryExperiment.swift | 190 | 185 |
| TraceAnalysis.swift | 660 | 658 |
| KeepAwakePolicy.swift | 33 | 32 |
| ActivityThrottle.swift | 70 | 64 |
| ResumeRecord.swift | 50 | 44 |
| Backoff.swift | 91 | 88 |
| Heartbeat.swift | 120 | 114 |
| StatusPresentation, PathClassifier, Transport (unchanged) | 214 | 214 |
| **Sources in scope** | **4326** | **4186** (−140) |

### Speed and power (P2.2)

- **One JSON encoder and decoder.** `ControlCodec` built a `JSONEncoder` for every control message
  sent and a `JSONDecoder` for every one received. A new internal `TopspotJSON` holds one sorted-keys
  encoder and one decoder, made once; `ControlCodec`, `ResumeRecord` and `RouteJournal` use them.
  Same configuration (`.sortedKeys`, decoder defaults), so the bytes and the accepted inputs are
  unchanged. Neither object is configured after creation, and `encode`/`decode` keep no state
  between calls, so sharing them is safe from any thread.
- **`ResumeRecord.decode`** passes the record's body slice to the decoder instead of copying it
  into a new `Data` first, as `ControlCodec.decode` already does with `data.dropFirst()`.
- **`Deadline.earliest`**, called after every machine event, finds the minimum through a lazy
  `compactMap` instead of building a second array. Same result: same order, same comparison.
- **`TraceAnalysis`** takes peak queue figures and the recovered count through lazy views instead
  of temporary arrays; `censoredCount` is `outageCount - recoveredCount` (every outage either
  recovered or not).
- **`DemandMeter`** keeps the gateway report and its receive time in one optional pair, so a
  sample reads one optional instead of two; its quiet check reads the figures it has just computed
  instead of going back through the measurement.

### What changed and why it is identical

- **`GatewayMachine`.** `controlUp`'s `didSet` now does what every assignment of it was followed
  by: `authenticated = false` and forgetting what the link learned (client features, the demand
  series, the last pong), then the existing deadline reset. The three assignments (`controlConnected`,
  `loseControl`, `dropClient`) each did exactly that right after, so the private
  `forgetControlLink` is gone. The tick, the accepted proposal and the demand sample build their
  effect lists in one expression each, in the same order; the refusal is an `if let`.
- **`GatewayDemand`.** The clock checks are one condition (a gap or a backwards clock clears the
  span start; only a backwards clock clears the send time). "Counter unchanged since the last
  report" is computed once and used both for the quiet count and for moving the span start, as
  both read `lastReport` at the same point. The sent report is built from the same queued bytes
  and age the candidate was built from; the initializer clamps the same way. `shouldSend` is one
  `||` chain in the old check order. `reset` uses tuple assignment.
- **`TransportCoordinator`.** The one-use `takeDemandInput` and `demotionFailed` are inlined
  (their D1.6 rationale stays as a comment); the policy switch forwards with `where` clauses and
  every other case returns nothing, as before.
- **`TransportPolicy.promotionFailed`** maps the backoff delay once: the same retry time is stored
  and returned, and `infinity`/nil when the budget is spent.
- **`PeerCandidates`.** A dial updates the picked entry once and stores it, instead of three
  dictionary writes. A failure clears the in-flight mark, sets the retry time and keeps the entry
  only if it is still advertised (an unadvertised entry was dropped before, so its retry time was
  never read). The rejection ring trims in one line.
- **`ActivityThrottle.shouldPush`.** One condition decides when an unchanged state is held back;
  every other path pushes. Same three outcomes; the private `push` helper is gone.
- **`RouteJournal`.** The restore plan reads the observed value before checking readability (a pure
  dictionary read), so the loop is one `if`/`else` chain in the same order. Route and zone
  validation are single expressions with the same checks.
- **`WakePlan.update`.** `guard earliest != requested` already covers "nothing pending": a nil
  `earliest` clears `requested` and returns nil, exactly as the removed branch did.
- **`ControlHeartbeat`** `start`/`stop`, `DemandMeter.clearWindow` and `GatewayDemand.reset` set
  their fields with one tuple assignment each.
- **`BLEFraming`.** Guards that only throw are on one line; the outbox's control pop is one line.
  The check order, the slot clearing before each throw and every error case are unchanged.
- Simple enum cases share a line (`BLEChannel` keeps raw values 0 and 1; `allCases` order and
  every raw value are unchanged).

### Left alone on purpose

- `StatusPresentation`, `PathClassifier` and `Transport`: one table or one switch per rule already.
- Hand-written Codable in `CapabilityAdvert`, `GatewayDemandReport` and `RecoverySettings` (see
  round 1), and every validation range and error case.
- `PeerCandidates` kept eager `filter` where the closure reads `configuration` or `isEligible`:
  a lazy filter's closure escapes, and an escaping closure cannot capture `self` in a mutating
  method.
- `DemandMeter.record` keeps its two `let` deltas rather than `windowUp &+= delta(...)`, which
  mixes an inout access with a mutating call on `self` in one expression and could not be checked
  for exclusivity without a compiler.

### Risks for the first compile

- `GatewayMachine.controlUp`'s `didSet` calls the mutating `demand.reset()` and writes four other
  stored properties; allowed in a struct, but it is new here.
- Tuple assignments with `nil` and with an element converted to an optional
  (`(isRunning, misses, probeAnsweredThisInterval, nextDue) = (true, 0, false, now + interval)`,
  `(pick.inFlightSince, pick.attempts, pick.retryAt) = (now, pick.attempts + 1, nil)`).
- `if let gateway` shorthand on a stored tuple property in `DemandMeter.record`.
- `case .promote where current == .bluetooth:` followed by `case .stay, .promote, .demote:` for
  exhaustiveness in `TransportCoordinator.observe`.
- `static let` of `JSONEncoder`/`JSONDecoder` in `TopspotJSON`: fine in Swift 5 mode; if strict
  concurrency is ever turned on and Foundation's coders are not `Sendable` there, mark the two
  properties `nonisolated(unsafe)`.

### For the integrator

- `Trace.swift` (not in this worker's files) still builds a sorted-keys `JSONEncoder` per export;
  it can use `TopspotJSON.encoder`.

## P2 · Network and BLE adapters, two app fixes (worker BC)

Round 5, 2026-12-19, worker BC. Scope: `TopspotNetwork/PeerWiFiLink.swift`, the four files in
`TopspotBluetooth/`, and three app files for the two defects listed under "Found, not changed" in
the app third pass. Nothing was compiled or run: this host has no Swift toolchain or Apple SDK, and
none of these files has ever been built. The power and speed changes are in docs/EFFICIENCY.md
[Network adapters](EFFICIENCY.md#network-adapters) (N1 to N3).

### Line counts

Counted with `wc -l` at the start and end of this pass.

| File | Before | After |
|---|---|---|
| TopspotNetwork/PeerWiFiLink.swift | 743 | 768 |
| TopspotBluetooth/BLELinkCore.swift | 168 | 230 |
| TopspotBluetooth/ControlCentral.swift | 383 | 302 |
| TopspotBluetooth/ControlPeripheral.swift | 300 | 218 |
| TopspotBluetooth/GATT.swift | 35 | 35 |
| **Adapters** | **1629** | **1553** (−76) |
| macOS/ClientController.swift | 896 | 901 |
| iOS/GatewayView.swift | 293 | 294 |
| Shared/RecordByteStream.swift | 130 | 136 |

PeerWiFiLink grew by the two power changes (N1 frame tracking, N2 write batching: +45 with their
comments) and shrank by the listener change below (−20). The BLE adapters lost 101 lines.

### What changed

- **BLE flow API written once.** `BLELinkCore` was a protocol whose extension held the shared
  pump, with every public flow method written twice as a forwarder (`send`, `canQueueControl`,
  `sendSealedControl`, `cancelPendingData`, `cutPendingData`, `discardInboundData`,
  `queuedDataBytes`, `flowMetrics`, `creditMode`, `negotiateCredit`, `receiveSealedCredit`) and
  the `onMessage`, `onProtocolError`, `onDataSpace`, `sealCredit`, `flow` and `clock` properties
  declared in both adapters. It is now their `NSObject` base class: it owns those properties and
  implements those methods once, and `ControlCentral` and `ControlPeripheral` override only
  `isLinkOpen`, `canWrite` and `write(_:on:)`. Every public name, signature, default and doc
  contract is unchanged for callers; the per-side wording ("the gateway's reassembly", "the Mac
  must call") now reads "the peer". The bodies are the old extension bodies, moved: same pump,
  same checks and order, same calls into `BLEFlowEndpoint`.
- **Listeners.** `HandshakeListener` became the public base class of `PeerWiFiListener` and
  `USBDataListener` instead of an object each one held and forwarded to. The three callback
  forwarders and `stop()` in each are gone (inherited); `PeerWiFiListener.acceptNext()` stays
  public as an override that calls the base. Same rule, same limits, same generations.
- **`PendingLinks.cancelAll`** cancels from the dictionary's values without building an array.
- **Mac pairing (defect, behaviour change on purpose).** A `.store` whose `store.addPaired`
  throws (the Keychain refused the write) now does what the iPhone does: it sends `.abort` and
  ends pairing with "Pairing could not be saved on this Mac. Nothing was paired." The phone list,
  the selected phone and the session driver are left as they were, so no half pairing is used.
  Before, the error was ignored: the menu said "Paired.", the phone was listed and selected and a
  driver was built for a key that was never saved, so the pairing vanished at the next launch.
  The iPhone may already have saved the Mac (its confirmation crossed first); it then lists a Mac
  that cannot connect until the user pairs again or removes it, the same as the reverse case
  already present on the iPhone.
- **iPhone rate text (defect).** `GatewayView.rate` turns a non-finite rate, or one at or above
  10^18 B/s, into zero instead of trapping in `Int64(_:)`, as the Mac's `MenuView.rate` does. The
  user sees the iPhone's usual zero text for those values ("Zero KB/s" from `ByteCountFormatter`'s
  `.file` style), where the app used to crash; every finite rate shows as before (negative still
  reads as zero, fractions still truncate).

### Why behaviour is identical (adapters)

- BLE: the pump, the sealed-grant staging, the channel-bits check, credit negotiation and the
  receive dispatch are the same code, moved from a protocol extension into the base class. The
  flow is now a stored property of the base class instead of a protocol requirement, so there is
  no witness table or modify accessor in between; no copy is added. Callbacks still run outside
  any flow access.
- Listeners: the base class holds the same state the held object did and runs the same code.
  Closures capture the listener object itself instead of the held core, both weakly.
- Wire bytes and order (N1, N2, N3): see docs/EFFICIENCY.md. N1 changes only how many bytes a
  read waits for; N2 only how many `connection.send` calls carry the session's output; N3 only
  whether a buffer is copied.

### Risks for the first Xcode build

- `public class BLELinkCore: NSObject` with internal `init(clock:)` and internal overridable
  `isLinkOpen`, `canWrite`, `write(_:on:)`; the overrides must stay in the class bodies (Swift
  does not allow overriding a non-`@objc` member from an extension).
- `public override func acceptNext()` raising the access of an internal base method (allowed).
- `try run(NWListener(using:on:), generation:)` in `USBDataListener.start`.
- `waiting = (waiting.sends + 1, waiting.bytes + bytes.count)` and `waiting = (0, 0)`: an
  unlabeled tuple assigned to a labeled tuple property.
- `let all = links.values; links = [:]` in `PendingLinks.cancelAll` keeps the old storage alive
  through the values view, as intended.
- `RecordByteStream` now hands the mux the delivered `Data` itself when a read takes all of it.
  Records come from `ChaChaPoly.open` and start at index 0; a caller that ever delivered a slice
  would pass a non-zero `startIndex` on to the mux, which indexes from `startIndex`.

## P2 · Trace, report and session driver, third pass (worker BE)

2026-12-19, worker BE. Scope: `Trace.swift`, `TraceReport.swift`, `SessionDriver.swift` and
`topspot-trace`. No test file was changed. Trace lines, the JSON export's bytes, the Markdown and
CSV reports, usage and error text and the command's exit codes are meant to stay byte for byte
the same. Nothing was compiled or run: the host has no Swift toolchain.

### Line counts

| File | Before | After |
|---|---|---|
| TopspotCore/Trace.swift | 313 | 311 |
| TopspotCore/TraceReport.swift | 1093 | 1078 |
| TopspotCore/SessionDriver.swift | 219 | 214 |
| topspot-trace/main.swift | 32 | 32 (unchanged) |
| Total | 1657 | 1635 |

Two earlier passes had already taken the easy lines, so most of this pass is less work per call
rather than fewer lines.

### What changed

- **Shared JSON coder.** `TraceRecorder.exportJSONLines` built a new `JSONEncoder` set to
  `[.sortedKeys]` on every export; it now uses `TopspotJSON.encoder`, which has exactly that
  setting and every other setting at its default (same key, date, data and float strategies). The
  report's screener used a new default `JSONDecoder` per pass (and per `rejectionReason(forLine:)`
  call); it now uses `TopspotJSON.decoder`, also all defaults. The export also encodes and turns
  each entry into text in one `compactMap` instead of two.
- **Recorder as a ring.** A full recorder used `removeFirst()`, which shifts all 4096 entries on
  every new entry. It now overwrites the oldest slot and moves a `head` index. `all` gives the
  same entries oldest first (the stored array as is until the recorder first fills, then the two
  halves joined), `dropped` counts the same way, and the export reads `all`. The cost moves from
  every record to each read of `all` after the recorder has filled, which is far rarer (export and
  the iPhone's diagnostics count).
- **One event, no temporary array.** `record(_:now:)` wrote entries from `entries(for:)`, which
  built an array for every event; it now appends `describe(event)` and, for `bleFlow` only, the
  `bleGrants` entry, in the same order with the same time. `entries(for:)` is gone (it was used
  nowhere else).
- **Screening without allocations.** `isSafeKind` and `isSafeValue` copied each string's scalars
  into an array, and `isSafeValue` built a `Set` of punctuation, for every line screened. They now
  read the scalar view directly and test punctuation against the fixed string. Same characters,
  same 32 and 96 scalar limits; a shared `isLetter` serves both.
- **Pooling in one pass.** `pool` walked each group's trials seven times and their outages three
  times (a flatMap, three filters, a layer loop, a compactMap and four reduces); it now walks
  them once. The
  sums add in the same trial order, so the floating-point totals are the same, and the reconnect
  and first-data samples keep their order. `summaryMarkdown` takes its six totals in one loop
  instead of six reduces and a filter, and a local `plural` writes "1 trial has" / "2 trials have".
- **Command line.** `usage` is a `static let` built once instead of a computed property built on
  every read (same text). `analyze`'s private `UsageProblem` error is gone: option problems throw
  the existing `InputError`, which carries the same message. Only option parsing throws inside that
  `do` (file reads are caught on their own lines), so the same text reaches standard error. The
  no-command case uses `failure(_:_:)`, which builds the same result. `mebibytes` is inlined into
  its one caller with the same arithmetic.
- **Session driver.** `post` snapshots its five counters in one labelled tuple, still read
  straight from the machine's stored properties (no copy of the machine), and compared at the same
  points: control timeouts before the effects run, data setup and heartbeat after. `resetDemand`
  is one line.

### Risks for the first build

- `guard entries.count == capacity else { return entries.append(entry) }` returns a `Void` call
  from a `Void` mutating method (allowed).
- `Array(entries[head...] + entries[..<head])`: `ArraySlice + ArraySlice`, a common idiom; if the
  compiler finds the `+` overloads ambiguous, write `Array(entries[head...]) + entries[..<head]`.
- `TopspotJSON` is internal and `static let` of non-Sendable `JSONEncoder` / `JSONDecoder`; it is
  used the same way by `ControlCodec` in Swift 5 mode. Both are now read from the recorder export
  and the report screener; they hold no per-call state.
- `SessionDriver.post` reads `heartbeatLosses`, `dataSetupTimeouts`, `connectTimeouts`,
  `authenticationTimeouts` and `proposalTimeouts` by name; another worker is editing
  `SessionMachine` at the same time and must keep those names.
- `pool` declares several variables of mixed inferred types in one `var` statement and assigns
  tuples to them; plain Swift, but untested here.
