# GatewayDriver: run the iPhone gateway to completion (R7)

2026-12-19, D1, Claude worker BT. **Nothing here was compiled.** `GatewayDriver` and its tests are
Linux package code, written by hand on a host with no Swift toolchain; CI runs them. The app edits
below are a plan for the integrator, not applied: `Topspot/` was not touched.

## Why

The Mac runs its session through `SessionDriver`, which runs each event to completion
(`docs/BUILD-RISKS.md` R7). The iPhone did not: `GatewayController` calls
`apply(gateway.handle(event, now: now))`, and several effect handlers call that again from inside the
`apply` loop. The nested event is handled at once, and the rest of the older pass then runs against
the newer state, with its older wake scheduled last. Example, pinned by
`GatewayDriverTests.testALossPostedFromInsideAnArmKeepsTheGraceWakeLast`. While the gateway serves on
peer Wi-Fi, it accepts a BLE proposal at t = 5 (setup wake 20). During that `.armData`, a nested
`.controlLost` starts the 30 s grace (wake 35). The outer pass then schedules 20 last. `WakeTimer`
keeps only the latest request, so it fires at 20. The tick at 20 asks for no new wake, because the
machine thinks 35 is already requested. The held session outlives its grace until some other event.

Today these app sites post from inside a pass:

| Site | Effect it runs inside | Event it hands the machine |
|---|---|---|
| `arm(_:)` without a session or key, or with no BLE session | `.armData` | `.dataLinkClosed` |
| `arm(.usb)` when the listener fails to start (`linkFailed`) | `.armData` | `.dataLinkClosed(.usb)` |
| `dropControl()` → `endPairing` | `.disconnectControl` | `.pairingInProgress(false)` |
| `dropControl()` → `closeAndReport(.bluetooth)` | `.disconnectControl` | `.dataLinkClosed(.bluetooth)` |
| `endClientSession()` when control broke (end of `apply`) | the pass's tail | `.dataLinkClosed`, `.controlLost` |
| the wake closure | (timer) | `.tick` |

## The driver

`Packages/TopspotCore/Sources/TopspotCore/GatewayDriver.swift` (public, Foundation only):

- `init(machine: GatewayMachine, scheduler: WakeScheduler, clock: @escaping () -> TimeInterval)`
- `machine` (read-only), `status`, `isHandling`
- `post(_ event:, tracing: [TraceEvent] = [], then: (() -> Void)? = nil)`
- `onEffects: (([GatewayEffect]) -> Void)?`: once per handled event, with the effects in order and
  the `.wake` left out. It is also called when there are no effects, as `apply` runs today.
- `onTrace: ((TraceEvent) -> Void)?`: the `tracing:` traces just before their event, then the tick's
  deadline traces (`dataLinkFailed` for D1.5, `controlTimeout(.authentication)` for D1.6) before its
  effects, as the app's wake closure records them today.
- `onStatus: ((GatewaySessionStatus) -> Void)?`: only when the status changes. Optional; the app does
  not need it.
- `sampleDemand(bytesFromInternet:bluetoothQueue:) -> Bool` and `sampleInterval(unattended:)`: the
  app's `sampleGatewayDemand` and its next-interval rule.
- `static traceStatus(of:cellular:)`: the app's `GatewayController.traceStatus`, moved so it is tested.

One pass runs in this order: the `tracing:` traces, `machine.handle(event, now: clock())`, the
deadline traces, `onEffects`, then the wake. The wake goes to the scheduler, and its fire posts
`.tick`. After that come `onStatus` and `then`. Anything posted during a pass is queued and handled
after it, first in first out. A wake that fires inside `schedule` is queued too.

If nothing posts from inside a callback, this is exactly what the app does now. The tests compare the
driver with the bare machine and the app's old tick tracing: three scripts and four seeded random
runs of 400 events.

## Adoption (GatewayController.swift; line numbers as of this round)

Every edit below is mechanical. After it, `grep -n "gateway.handle" Topspot/iOS` must find nothing.
`gateway` becomes a get-only computed property, so the compiler rejects any call site that was missed.

### 1. Properties and init

Before (lines 69, 121, 139):

```swift
    private var gateway: GatewayMachine
    ...
    private let wake = WakeTimer()
    ...
        gateway = GatewayMachine(pairedClients: peers, localTransports: [.bluetooth, .peerWiFi, .usb])
```

After:

```swift
    /// R7: runs every gateway event to completion (docs/GATEWAY-DRIVER.md).
    private let driver: GatewayDriver
    private var gateway: GatewayMachine { driver.machine }
    ...
    // (the `wake` property is removed: the driver owns the wake through GatewayWakeScheduler)
    ...
        driver = GatewayDriver(machine: GatewayMachine(pairedClients: peers, localTransports: [.bluetooth, .peerWiFi, .usb]),
                               scheduler: GatewayWakeScheduler(), clock: { ProcessInfo.processInfo.systemUptime })
        // Every stored property is now set, so the callbacks may capture self.
        driver.onEffects = { [weak self] effects in self?.apply(effects) }
        driver.onTrace = { [weak self] event in self?.record(event) }
```

Add this at file scope. Its clock is the controller's `now`:

```swift
/// P2.2: the gateway driver's single wake on the shared `WakeTimer`; a new request replaces the
/// pending one. A separate object, so the driver does not retain the controller.
private final class GatewayWakeScheduler: WakeScheduler {
    private let timer = WakeTimer()
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        timer.schedule(at: time, now: ProcessInfo.processInfo.systemUptime, fire)
    }
}
```

### 2. Plain call sites (one line each)

| Line | Before | After |
|---|---|---|
| 157 | `self.apply(self.gateway.handle(.cellularChanged(available), now: self.now))` | `self.driver.post(.cellularChanged(available))` |
| 169 | `apply(gateway.handle(.usbAttachment(true), now: now))` | `driver.post(.usbAttachment(true))` |
| 176 | `apply(gateway.handle(.userStart, now: now))` | `driver.post(.userStart)` |
| 187 | `apply(gateway.handle(.userStop, now: now))` | `driver.post(.userStop)` |
| 248 | `apply(gateway.handle(.clientRevoked(client), now: now))` | `driver.post(.clientRevoked(client))` |
| 313 | `self.apply(self.gateway.handle(.controlLost, now: self.now))` | `self.driver.post(.controlLost)` |
| 345 | `apply(gateway.handle(.controlConnected, now: now))` | `driver.post(.controlConnected)` |
| 407 | `apply(gateway.handle(.controlLost, now: now))` | `driver.post(.controlLost)` |
| 941 | `apply(gateway.handle(.pairingInProgress(true), now: now))` | `driver.post(.pairingInProgress(true))` |
| 1008 | `apply(gateway.handle(.clientPaired(client), now: now))` | `driver.post(.clientPaired(client))` |
| 1026 | `apply(gateway.handle(.pairingInProgress(false), now: now))` | `driver.post(.pairingInProgress(false))` |

### 3. `apply`: the wake case (lines 509-524)

Before:

```swift
            case .wake(let time):
                // P2.2: the gateway's latest request is always its earliest deadline, so a new
                // wake replaces the pending one.
                wake.schedule(at: time, now: now) { [weak self] in
                    guard let self else { return }
                    let missed = self.gateway.dataSetupTimeouts
                    let unauthenticated = self.gateway.authenticationTimeouts
                    let effects = self.gateway.handle(.tick, now: self.now)
                    if self.gateway.dataSetupTimeouts != missed, let kind = self.gateway.lastDataSetupTimeout {
                        self.record(.dataLinkFailed(kind))  // D1.5: armed but never bound
                    }
                    if self.gateway.authenticationTimeouts != unauthenticated {
                        self.record(.controlTimeout(.authentication))  // D1.6: connected, never authenticated
                    }
                    self.apply(effects)
                }
```

After:

```swift
            case .wake:
                // Never passed: GatewayDriver schedules the wake after this pass, posts the tick and
                // traces its missed deadlines (P2.2, D1.5, D1.6).
                break
```

The rest of `apply` stays as it is, including `controlBroken`, the after-pass refresh and
`endClientSession()`. The signature stays `private func apply(_ effects: [GatewayEffect])`.

### 4. Control from the Mac (lines 362-388)

Before:

```swift
            case .control(let plaintext):
                secure = link
                guard let peer = link.peer else { return endClientSession() }
                if !controlProven {
                    controlProven = true
                    apply(gateway.handle(.clientAuthenticated(peer), now: now))
                }
                // Not running, revoked, or another Mac while a session is held: the
                // machine did not take this peer, so it gets no control at all.
                guard peer == gateway.client else { return endClientSession() }
                // B2.3 (not yet compiled): ...
                if BLECreditGrant.isGrant(plaintext) { return peripheral.receiveSealedCredit(plaintext) }
                let message = try ControlCodec.decode(plaintext)
                if case .capabilities(let advert) = message { ... }
                if case .proposeMode(let proposal) = message { ... }
                apply(gateway.handle(.received(message), now: now))
            }
```

After (the two `if case` blocks move into the new function unchanged):

```swift
            case .control(let plaintext):
                secure = link
                guard let peer = link.peer else { return endClientSession() }
                guard !controlProven else { return receivedControl(plaintext, from: peer) }
                controlProven = true
                // R7: read on once the machine has handled the authentication, even if this message
                // arrived inside a driver pass.
                driver.post(.clientAuthenticated(peer)) { [weak self] in self?.receivedControl(plaintext, from: peer) }
            }
```

```swift
    /// Opened control from the Mac, once the machine has heard of its authentication.
    private func receivedControl(_ plaintext: Data, from peer: PeerID) {
        // The authentication's own pass may have ended the session (a control queue too full for
        // the capability advert); `then` runs before the loss it queued is handled.
        guard !quarantined else { return }
        // Not running, revoked, or another Mac while a session is held: the
        // machine did not take this peer, so it gets no control at all.
        guard peer == gateway.client else { return endClientSession() }
        // B2.3 (not yet compiled): sealed BLE credit grants go to the flow, and the Mac's
        // advert decides whether grants travel sealed or, for an older Mac, in plaintext.
        if BLECreditGrant.isGrant(plaintext) { return peripheral.receiveSealedCredit(plaintext) }
        // Malformed control ends the session, as the `catch` in `received` did.
        guard let message = try? ControlCodec.decode(plaintext) else { return endClientSession() }
        if case .capabilities(let advert) = message { /* unchanged */ }
        if case .proposeMode(let proposal) = message { /* unchanged */ }
        driver.post(.received(message))
    }
```

### 5. Demand sampling (lines 603, 609, 632-646)

Before:

```swift
        if !sampleGatewayDemand(internetBytes: snapshot.rx) { activity.update(summary()) }
        ...
        let next = gateway.client == nil ? Self.unattendedSampleInterval : gateway.recommendedSampleInterval
```

After (and delete `sampleGatewayDemand(internetBytes:)`):

```swift
        let sampled = driver.sampleDemand(bytesFromInternet: snapshot.rx) {
            // Read only while BLE carries data; peer Wi-Fi and USB socket buffers are not visible.
            let flow = peripheral.flowMetrics
            return (bytes: flow.queuedDataBytes + (bleData?.backlogBytes ?? 0), oldestAge: flow.oldestQueuedAge)
        }
        if !sampled { activity.update(summary()) }
        ...
        let next = driver.sampleInterval(unattended: Self.unattendedSampleInterval)
```

### 6. Data links (lines 651-656, 699-703, 738-743, 771-782)

`arm(_:)`. The same change applies to both failure returns, the first with `kind` and the second with `.bluetooth`:

```swift
            record(.dataLinkFailed(kind))
            return apply(gateway.handle(.dataLinkClosed(kind), now: now))
```

becomes

```swift
            // R7: queued behind the rest of the pass that armed it, with its trace.
            return driver.post(.dataLinkClosed(kind), tracing: [.dataLinkFailed(kind)])
```

`linkReady`:

```swift
    private func linkReady(_ kind: TransportKind, path: ObservedPath? = nil) {
        if let path { record(.pathAccepted(path, for: kind)) }  // T1.4
        record(.dataLinkReady(kind))
        apply(gateway.handle(.dataLinkBound(kind), now: now))
        if gateway.active == kind { startMux(on: kind) }
    }
```

becomes

```swift
    private func linkReady(_ kind: TransportKind, path: ObservedPath? = nil) {
        var traces: [TraceEvent] = []
        if let path { traces.append(.pathAccepted(path, for: kind)) }  // T1.4
        traces.append(.dataLinkReady(kind))
        // R7: the mux starts once the machine has bound the link, even inside a driver pass.
        driver.post(.dataLinkBound(kind), tracing: traces) { [weak self] in
            guard let self, self.gateway.active == kind else { return }
            self.startMux(on: kind)
        }
    }
```

`linkFailed` and `closeAndReport`:

```swift
    private func linkFailed(_ kind: TransportKind) {
        record(.dataLinkFailed(kind))
        closeAndReport(kind)
    }

    private func closeAndReport(_ kind: TransportKind) {
        close(kind)
        apply(gateway.handle(.dataLinkClosed(kind), now: now))
    }
```

become

```swift
    private func linkFailed(_ kind: TransportKind) {
        closeAndReport(kind, tracing: [.dataLinkFailed(kind)])
    }

    private func closeAndReport(_ kind: TransportKind, tracing traces: [TraceEvent] = []) {
        close(kind)
        driver.post(.dataLinkClosed(kind), tracing: traces)
    }
```

### 7. Trace status (lines 910-919 and 922)

Delete `static func traceStatus(of:cellular:)` and, in `recordStatusIfChanged`, use:

```swift
        let current = GatewayDriver.traceStatus(of: gateway, cellular: cellularAvailable)
```

## Behaviour differences

1. **A post from inside a pass is queued.** It is handled after the current pass's effects,
   `refreshPublished`, `recordStatusIfChanged` and `activity.update`, and after its wake. This
   affects only the sites in the first table. Every effect then runs against the state it was
   computed for, and the last wake requested is the machine's latest. Example: an arm that cannot
   start still sends its acceptance in the same pass, as today. Then the close is handled, and the
   Mac's setup deadline ends that path, as today.
2. **The wake is scheduled after `apply` returns**, not inside its loop. `WakeTimer` fires
   asynchronously, so the only observable change is the order across passes. That order now follows
   the machine.
3. **Deadline traces come from the driver.** It checks the counters on every pass, but only a tick
   changes them, so the records are the same as today's.
4. **Traces passed with `tracing:`** are recorded when their event is handled. At top level that is
   the same instant as today. When the event is queued, the trace comes after the current pass's
   traces and stays next to its event. In `linkFailed`, `dataLinkFailed` is now recorded just after
   `close(kind)` rather than just before it. `close` records nothing.
5. **`then` runs right after its own event's pass**, before work that pass queued. Today that work
   ran nested, before the code that followed the call. For this reason `receivedControl` checks
   `quarantined` first. After that check, the outcome of each path is the same as today, and so is
   the order in which the machine hears the events.
6. **`sampleDemand` checks `machine.running`**, not the controller's `running`. The two agree
   whenever the sampler fires: `start()` sets both before sampling starts, and `stop()` stops
   sampling just after `.userStop`.
7. **No retain cycle.** The driver holds `GatewayWakeScheduler`, not the controller. The callbacks
   capture `self` weakly.

The `controlBroken` handling, the effect order inside a pass, `refreshPublished` after every pass
(including passes with no effects) and the published values are unchanged.

## After adoption

- Update `docs/BUILD-RISKS.md` R7: "iPhone: `GatewayController` posts through `GatewayDriver`
  (docs/GATEWAY-DRIVER.md)".
- Device check: hold a session on peer Wi-Fi, end control during a BLE proposal, and confirm that
  the trace shows the grace ending at 30 s. Before this change the session could outlive its grace.
- Rollback: revert the GatewayController edit. The driver is additive and nothing else uses it.
