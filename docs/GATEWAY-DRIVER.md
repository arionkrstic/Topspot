# GatewayDriver: run the iPhone gateway to completion (R7)

`GatewayDriver` (`Packages/TopspotCore/Sources/TopspotCore/GatewayDriver.swift`, public, Foundation
only; tests in `Tests/TopspotCoreTests/GatewayDriverTests.swift`, run on Linux in CI) runs every
`GatewayMachine` event to completion, as `SessionDriver` does for the Mac ([BUILD-RISKS.md](BUILD-RISKS.md) R7).

**Status: adopted in `Topspot/iOS/GatewayController.swift`, 2026-12-19 (D1.10, worker BV, commit
c6c8b07; driver added by worker BT in c90804b). Not compiled** (no Swift toolchain or Apple SDK
here); compile risk is BUILD-RISKS spot 18. `grep -n "gateway.handle" Topspot/iOS` finds nothing.
The plan's full before/after code is in c90804b and c6c8b07.

## Why

The controller called `apply(gateway.handle(event, now: now))`, and several effect handlers called it
again from inside the `apply` loop. The nested event ran at once and the rest of the older pass then
ran against newer state, with its older wake scheduled last. Pinned by
`GatewayDriverTests.testALossPostedFromInsideAnArmKeepsTheGraceWakeLast`: serving on peer Wi-Fi, a
BLE proposal accepted at t = 5 (setup wake 20) with a nested `.controlLost` (grace wake 35) left
`WakeTimer` holding 20, and the held session outlived its 30 s grace until some other event.

## The driver

- `init(machine:scheduler:clock:)`; `machine` (read-only), `status`, `isHandling`.
- `post(_:tracing: [TraceEvent] = [], then: (() -> Void)? = nil)`.
- `onEffects` (once per handled event, effects in order, `.wake` left out, also when empty),
  `onTrace` (the `tracing:` traces just before their event, then the tick's deadline traces:
  `dataLinkFailed` for D1.5, `controlTimeout(.authentication)` for D1.6), `onStatus` (on change only;
  unused by the app).
- `sampleDemand(bytesFromInternet:bluetoothQueue:) -> Bool`, `sampleInterval(unattended:)` and
  `static traceStatus(of:cellular:)`, moved out of the controller so they are tested.

One pass: the `tracing:` traces, `machine.handle(event, now: clock())`, the deadline traces,
`onEffects`, the wake (to the scheduler; its fire posts `.tick`), `onStatus`, then `then`. Anything
posted during a pass, a wake that fires inside `schedule` included, is queued and handled after it,
first in first out. With no post from inside a callback this is exactly the old behaviour; the tests
compare the driver with the bare machine and the old tick tracing (three scripts, four seeded random
runs of 400 events).

## In the app

`driver` is a `let`; `gateway` is a get-only `driver.machine`, so a missed call site cannot compile.
`onEffects` runs `apply`, `onTrace` runs `record`, both capturing `self` weakly. The file-scope
`GatewayWakeScheduler` wraps `WakeTimer`, so the driver does not retain the controller. Every former
`gateway.handle` site posts; `linkReady`, `linkFailed`, `closeAndReport` and the failed arms pass their
traces with `tracing:`; `linkReady` starts the mux in `then`; authenticated control is read in
`receivedControl(_:from:)`, run in the `then` of `.clientAuthenticated` for the first sealed message.
Kept as they were: the security checks (`quarantined`, `controlProven`, `peer == gateway.client`,
`allowedKeys` against `gateway.pairedClients`, the mux owner check), every trace event and
user-visible string, and the day's earlier fixes (B2.6 channel, Q1.5 identity checks, the advertising
stop when an unused pairing window lapses, the `dataLinks[.usb] == nil` guard).

Sites that post from inside a pass, and so are now queued: `arm(_:)` without a session or key, or
with no BLE session, and a USB listener that fails to start (`.dataLinkClosed`); `dropControl()` →
`endPairing` (`.pairingInProgress(false)`) and → `closeAndReport(.bluetooth)`; `endClientSession()`
after a control message that could not be queued (`.dataLinkClosed` per path, then `.controlLost`);
`receivedControl` in its `then` (`.received`, or the session end for a client that is not the
machine's or malformed control); the wake's `.tick`.

## Behaviour that changed

1. **A post from inside a pass is queued**, after the pass's effects, `refreshPublished`,
   `recordStatusIfChanged`, `activity.update` and its wake. Every effect then runs against the state
   it was computed for, and the last wake requested is the machine's latest. An arm that cannot
   start still sends its acceptance first, then the close is handled.
2. **The wake is scheduled after `apply` returns**, not inside its loop; `WakeTimer` fires
   asynchronously, so only the order across passes changes, and it now follows the machine.
3. **Deadline traces come from the driver**: counters are checked every pass but only a tick changes
   them, so the records are the same.
4. **`tracing:` traces are recorded when their event is handled**: the same instant at top level;
   queued, they follow the current pass's traces and stay next to their event. In `linkFailed`,
   `dataLinkFailed` now follows `close(kind)` (which records nothing).
5. **`then` runs right after its own event's pass**, before work that pass queued (formerly nested
   and earlier), so `receivedControl` checks `quarantined` first; after that each path's outcome and
   the order the machine hears events are unchanged.
6. **`sampleDemand` checks `machine.running`**, not the controller's `running`; they agree whenever
   the sampler fires (`start()` sets both before sampling, `stop()` stops sampling after `.userStop`).
7. **No retain cycle**: the driver holds the scheduler, not the controller.

The `catch` in `received` now covers only a failed open (unknown Mac, tampering, replay); malformed
control ends the session from `receivedControl` through the same `endClientSession`. Each event path
(authenticate, quarantine, propose, arm/bind/close per link, BLE ready deadline, pairing window,
revoke, Stop, ticks, client loss, sampling) was walked once against the old code by worker BV; no
difference beyond the list above (record in c6c8b07).

## Open

- **Xcode build** (spot 18).
- **Device check:** hold a session on peer Wi-Fi, end control during a BLE proposal, and confirm the
  trace shows the grace ending at 30 s (before the change the session could outlive it).
- **Rollback:** revert the GatewayController edit of c6c8b07; the driver is additive.
