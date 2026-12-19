# Topspot · wakeups and radio use (P2.2)

Status 2026-12-19: logic and tests are written in `TopspotCore`. Nothing here has been compiled, run on a device or measured. Every figure below is computed from the rules in the code, not from a power meter. The app edits in section 4 are not applied; they are for the integrator.

## 1 · What changed

**One wake per event.** `SessionMachine` and `GatewayMachine` no longer emit a `.wake(at:)` for every deadline they set. Each computes `nextDeadline` from its state: the earliest time a `tick` would act on something. On the Mac that is the heartbeat, the end of the control-loss grace for live data, a recovery attempt, the authentication, setup and proposal answer deadlines (D24, D25), and a data retry. On the iPhone it is the armed path's setup deadline, the authentication deadline (unless pairing holds the link) and the grace window. After every event the machine emits at most one wake, for `nextDeadline`, and only when it differs from the wake it already requested (`WakePlan`). A deadline counts only while `tick` would act on it, so a wake never repeats without progress (for example a pending recovery while a connection attempt runs is not a deadline). `tick` with nothing due returns nothing.

Before, a scheduler that let a later request replace an earlier one, which `WakeScheduler` has always allowed, could lose a deadline: a control loss with live data emitted the grace wake and then the recovery wake, and keeping only the latest lost the grace window. Now the latest request is always the earliest pending deadline, so both kinds of scheduler are correct. Only a scheduler that keeps one timer removes the stale wakeups of deadlines met early (an authentication, an answered proposal, a path that became ready).

**Idle sampling.** `DemandMeter.recommendedInterval`, `TransportCoordinator.recommendedSampleInterval(now:)`, `SessionDriver.recommendedSampleInterval`, `GatewayDemand.recommendedInterval` and `GatewayMachine.recommendedSampleInterval` tell the apps how long they may wait before the next demand reading. The rules:

- 1 s (the meter's interval) until a baseline exists, and after any sample that is not quiet. A quiet sample offers under 1,000 B/s (`quietRate`, far below the 30 KB/s promotion rate), has nothing queued and saw no delay.
- 4 s (`idleInterval`) after 3 quiet samples in a row (`quietSamplesBeforeIdle`). The idle interval is clamped to `maximumGap - interval` (4 s with the 5 s D16 gap), so a reading on the slower timer is still a sample and the first report after a quiet period still carries a span.
- On the Mac, 1 s whenever a BLE control ping waits for its answer or a proposal or candidate is in flight. In Auto, when a demotion falls due sooner than 4 s from now, the next reading is set for that time, so an idle peer Wi-Fi link still moves to BLE on time.
- On the iPhone, 4 s whenever no report can go out (stopped, no authenticated client, or a client that did not ask for reports), and the gateway's own rule otherwise: 1 s while a download runs, data is queued or a series starts.

**One ping for two checks.** The D18 latency probe already pings only in Auto, while BLE carries data that is flowing, and stops otherwise. The W2.3 heartbeat (off by default) now sends no ping for an interval in which the peer answered a probe: `ControlHeartbeat.noteProbeAnswer`, fed by the Mac's machine for every pong outside the heartbeat's identifier range. Misses are counted as before, so the loss bound of `(3 + 1) × interval` is unchanged, and at all other times the heartbeat pings exactly as before.

**Less code.** The per-deadline `let deadline = now + x; ...; return [..., .wake(at: deadline)]` code is gone from both machines, `retryIfNeeded` became `scheduleDataRetry` with no wake effect, and the two hand-rolled clamps in `DataSetupDeadlines` and `ControlDeadlines` share `Deadline.clamped(_:to:)`. `Deadline` and `WakePlan` live in `Backoff.swift` next to `RetryBackoff`.

## 2 · Wakeups per minute, before and after

Computed from the logic with default settings. "After" assumes the app edits in section 4. Data and radio activity caused by the user's own traffic are not counted.

| Situation | Before | After |
|---|---|---|
| Mac, session up, idle (any mode, no heartbeat) | 60 sampler | 15 sampler (1 s for 3 s, then every 4 s) |
| Mac, session up, idle, 5 s heartbeat | 60 sampler + 12 heartbeat | 15 + 12 |
| Mac, traffic flowing | 60 sampler | 60 sampler |
| Mac, Auto on BLE, traffic flowing, 5 s heartbeat: BLE control pings | 12 probe + 12 heartbeat | 12 probe, no heartbeat ping |
| Mac, Auto on BLE, idle, 5 s heartbeat: BLE control pings | 12 heartbeat | 12 heartbeat (probe stops when no data flows) |
| iPhone, serving, idle | 60 sampler | 15 sampler |
| iPhone, running, no client or client without reports | 60 sampler | 15 sampler |
| iPhone, download running or data queued | 60 sampler | 60 sampler |

Machine wakes are rare and event-driven, so they are counted per scenario. Each line is checked in `PowerTests.swift` with a one-timer scheduler, and the "before" count is what the earlier code emitted, each wake one timer and one wakeup:

| Scenario | Before | After (one timer) |
|---|---|---|
| Mac: connect, authenticate, Auto proposal, peer Wi-Fi ready | 3 (all stale) | 1 stale |
| Mac: the Auto script of `RecoverySwitchMachineTests` (control lost at 10 with live data, back at 12) | 6 | 2 |
| Mac: control lost, three reconnections that never authenticate, grace closes at 40 | 10 | 8, each doing work |
| iPhone: link armed and bound, control lost, two unauthenticated reconnections, grace closes | 7 | 3 |

With the current apps, which schedule one `asyncAfter` per wake and never cancel one, the machine requests about as many wakes as before and every one still fires: the stale wakeups go away only with the one-timer scheduler.

**Trade-offs.** A burst that starts just after an idle reading is seen at the next reading, at most 4 s later instead of 1 s, and readings are 1 s apart from that sample on. A sustained-demand promotion (D03: above 30 KB/s for 3 s) therefore comes at most 3 s later, within 3 s + 4 s of the burst's start (`testABurstAfterIdlePromotesWithinTheD03WindowPlusTheIdleInterval`); a backlog or delay promotion at most 4 s after it builds (`testABacklogAfterIdlePromotesAtTheNextReading`). Demotion is not delayed. On the iPhone, the first report of a download that starts while idle can come up to 4 s later, with its span intact. A gateway report received more than 3 s before the Mac's next idle reading is ignored as stale (D18), but the Mac's own counters show the traffic at that reading and the next reading, 1 s later, takes the next report. Displayed rates refresh every 4 s while idle. The heartbeat change does not move the loss bound. None of this changes which transport is used, how BLE control is authenticated or any deadline's length.

## 3 · Tests

`Packages/TopspotCore/Tests/TopspotCoreTests/PowerTests.swift`: wake counts and on-time deadlines under a one-timer scheduler for both machines, `scheduledWake == nextDeadline` after every event, at most one wake per event, idempotent ticks, no wake for a deadline a tick cannot act on, the meter's and the gateway's idle rules and bounds, a burst, a backlog and a demotion after idle, no idle interval while a path is negotiated, and one ping serving the heartbeat and the probe. `SoakTests` now checks after every step, on both ends, that the one requested wake equals the earliest deadline and that a tick is scheduled at or before it; its existing checks still bound every wait from above. Tests whose exact effect lists changed say why next to the assertion.

## 4 · App edits for the integrator (applied in source 2026-12-19, not yet compiled)

Since P2.3 the single wake timer lives in `WakeTimer` (Topspot/Shared/SessionSupport.swift), used by both apps; the snippets below show the logic it replaced.

**Mac, `Topspot/macOS/ClientController.swift`.** Keep one wake timer, so a later request replaces the earlier one. Add a 1 ms margin so the tick never runs before the deadline on the driver's clock:

```swift
    private var pendingWake: DispatchWorkItem?

    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) {
        // P2.2: the machine's latest request is always its earliest deadline; replace the timer.
        pendingWake?.cancel()
        let item = DispatchWorkItem(block: fire)
        pendingWake = item
        let delay = max(0, time - ProcessInfo.processInfo.systemUptime) + 0.001
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
```

Sample at the recommended interval instead of every second. In `startSampling()` replace the repeating schedule with a one-shot one:

```swift
        timer.schedule(deadline: .now() + Self.sampleInterval, leeway: .milliseconds(50))
```

and add, then call at the top of `sampleDemand()` right after the two guards:

```swift
    /// P2.2: the next reading comes when the driver says it may (1 s, or 4 s while idle).
    private func scheduleNextSample() {
        guard let sampler else { return }
        let interval = driver.recommendedSampleInterval
        sampler.schedule(deadline: .now() + interval, leeway: .milliseconds(interval > Self.sampleInterval ? 250 : 50))
    }
```

```swift
        defer { scheduleNextSample() }
```

`sampleInterval` stays 1 s and is the first reading's delay. Keep leeway at or below 250 ms so a 4 s reading stays inside the meter's 5 s gap.

**iPhone, `Topspot/iOS/GatewayController.swift`.** In `apply(_:)`, replace the body of `case .wake(let time):` so a new wake replaces the pending one (`pendingWake` is a new `private var pendingWake: DispatchWorkItem?`):

```swift
            case .wake(let time):
                // P2.2: the gateway's latest request is always its earliest deadline.
                pendingWake?.cancel()
                let item = DispatchWorkItem { [weak self] in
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
                pendingWake = item
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - now) + 0.001, execute: item)
```

Sample at the gateway's recommended interval. Add `private var samplerInterval: TimeInterval = 1`, set it to 1 where `startSampling()` creates its timer, and at the end of `sample()`:

```swift
        // P2.2: read every 4 s while the gateway is idle or no report can go out.
        let next = gateway.recommendedSampleInterval
        if next != samplerInterval, sampler != nil {
            sampler?.invalidate()
            let timer = Timer(timeInterval: next, repeats: true) { [weak self] _ in self?.sample() }
            timer.tolerance = next > 1 ? 0.5 : 0.25
            RunLoop.main.add(timer, forMode: .common)
            sampler = timer
            samplerInterval = next
        }
```

Keep the tolerance at or below 0.5 s, so an idle reading stays inside the gateway's 5 s gap. The Live Activity is unaffected: `ActivityThrottle` pushes throughput at most every 30 s.

## 5 · What stays to be measured (B2.2, B1.2, P1, Q1.1)

- Whether fewer timer wakeups lower the Mac's and the iPhone's energy impact measurably, with the session idle, with Live Activity on and off, screen on and locked. Measure with the same trial protocol as W2 (evidence/README.md) and report energy per hour for before and after builds.
- Promotion latency after idle on devices: the logic bound is 3 s + 4 s from a burst's start; measure it with a real application burst (B2.2 traffic set) and check it against interactive use.
- Whether the iPhone's timer fires on schedule while the app is backgrounded under `bluetooth-peripheral`; a timer that does not fire is not a wakeup but also takes no reading (D16 gaps).
- BLE control airtime with and without the heartbeat while BLE carries data (D03 asks to measure mandatory control overhead).
- The idle thresholds (1,000 B/s, 3 samples, 4 s) are hypotheses, like the D03 thresholds; calibrate them in the same trials.
