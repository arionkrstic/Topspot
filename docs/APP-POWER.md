# Topspot · app power (P2.5)

Status 2026-12-19: app-side changes in `Topspot/`. Nothing here has been compiled, run on a device or measured. Every figure is computed from the code, not from a power meter or Instruments. Builds on P2.2 (docs/POWER.md): the machines' single wake timer and the 1 s / 4 s demand samplers are unchanged except where stated.

## 1 · Changes

**Publish only on change.** `assignIfChanged(_:_:)` (Topspot/Shared/SessionSupport.swift) sets a `@Published` property only when the value differs. A `@Published` setter announces a change even for the same value, and each announcement re-evaluates every view observing the object.

- iPhone `refreshPublished()` runs after every effects pass: each control message, each demand reading, each cellular change. It assigned four properties every time. Now an unchanged pass publishes nothing.
- iPhone Bluetooth availability, Mac keep-awake note and USB note use the same helper.
- iPhone `DeviceConditions.refresh()`: a battery-level notification no longer republishes heat and charging state.

**Traffic observed on its own.** `LiveValue<Value>` (SessionSupport.swift) holds one value and publishes only when it changes. The Mac's `TrafficSummary` and the iPhone's `GatewayTraffic` moved into it.

- Mac: `TrafficView` alone observes it. Before, each sample made seven `@Published` writes (`traffic.x = …`), and each re-evaluated the app body (menu bar label and menu content) and `MenuView`.
- iPhone: a new `TrafficRows` view alone observes it. Before, each sample re-evaluated the whole `GatewayView` list. If Diagnostics was open, it also re-encoded the whole trace as JSON for its share item.

**iPhone sampler with no client.** No byte can move without an authenticated client, because the mux ends with its client, and no demand report can go out. The sampler now runs every 30 s (`unattendedSampleInterval`, 3 s tolerance) instead of every 4 s. It runs only to keep the Live Activity's once-a-minute refresh going, which keeps it from going stale (stale after 120 s; worst gap between refreshes is now 93 s).

- `followClient()` switches the interval as soon as a client authenticates or goes, not at the next reading.
- A new client gets a fresh meter baseline, so its first rates do not span the 30 s gap.
- With no client, the rates read 0 at once.
- Demand reports, the D16 5 s gap rule and the P2.2 1 s / 4 s rules are untouched while a client is there.

**Live Activity.** Before, each sample called `activity.update` twice: once directly and once in the effects pass its demand reading ran. It now calls it once.

`GatewayActivity.start()` now records the requested content in `ActivityThrottle`. The effects pass right after Start, and a revoke's restart, no longer sends the same content to ActivityKit a second time.

`ActivityThrottle`, the 30 s throughput limit and the once-a-minute stale refresh (D06) are unchanged.

**Cellular path updates.** `NWPathMonitor` can report a new path while cellular stays as it was. Before, each such update ran the whole effects pass and republished the screen. Now it returns at once. The machine already ignored such updates (`cellularChanged` guard), and the trace already recorded only real changes.

**Pairing lockout countdown.** The text shows whole minutes ("9 minutes", "less than a minute"). The 1 s `TimelineView` became an explicit schedule. It redraws now, 0.5 s after each whole minute left is reached, and 0.5 s after the end, when the Pair button returns (`GatewayView.lockoutRedraws`).

**Battery and heat readings follow the scene.** `GatewayView` stops `DeviceConditions` (its observers and battery monitoring) when the scene goes to the background. It starts it again, with a fresh reading, when the scene becomes active. Pocket Mode is foreground-only, ends on any scene change and enables battery monitoring itself, so its low-battery exit still works.

**Keep-awake follows heat and power (Mac).** `KeepAwakePolicy` was evaluated only at status changes, so a Mac that got hot or fell below 20 % battery mid-session kept its assertion until the next status change. While the user has opted in and the session has Internet, `KeepAwake` now observes `thermalStateDidChangeNotification` and an IOKit power-source run-loop source. It re-evaluates on each event, so the assertion is released when the safety stop happens and taken again when the Mac cools or is plugged in. Neither notification polls. Both are removed when the policy has nothing to decide and in `deinit`.

**Mac sampler leeway.** 1 s readings get 100 ms of leeway (was 50 ms), the 10 % the system uses to coalesce timers. 4 s readings keep 250 ms, inside the meter's 5 s gap rule.

## 2 · Computed savings

| Situation | Before | After |
|---|---|---|
| iPhone running, no client: sampler wakeups | 15/min | 2/min |
| iPhone serving, idle: `GatewayView` body evaluations from samples and their effects passes | ≥ 15/min (5 announcements each) | 0 (`TrafficRows`: 0 while totals are steady) |
| iPhone serving, traffic: `GatewayView` body evaluations | ≥ 60/min plus one per control message | only on real state changes; `TrafficRows` ≤ 60/min |
| iPhone, Diagnostics open while serving: full trace JSON encodes | one per evaluation above | only on real state changes |
| iPhone `activity.update` calls per sample | 2 | 1 |
| iPhone ActivityKit updates per Start | request + 1 identical update | request only |
| iPhone pairing lockout on screen: redraws | 60/min (86,400 over a 24 h lockout) | 1/min (≤ 1,442) |
| iPhone in background: battery/heat notifications handled, screen re-evaluations | each notification | none |
| Mac session online, any sample: app body + `MenuView` evaluations | 1 per sample (7 announcements) | 0; `TrafficView` 1 per sample |
| Mac session not yet online, idle: traffic announcements | 7 per sample | 0 |
| Mac keep-awake on, Mac gets hot or battery < 20 % mid-session | assertion held until the next status change | released on the notification |

Coalescing: SwiftUI batches announcements within one run-loop turn, so "evaluations" counts turns, not setter calls.

## 3 · Considered and left alone

- `NWPathMonitor` stays on for the app's life. It is event-driven, and the screen shows cellular while stopped.
- The machines' `WakeTimer` keeps its default leeway, because deadlines are protocol timeouts.
- USB's 3 s usbmuxd restart only runs while usbmuxd is unreachable.
- Gating the Mac's traffic publishing on the menu being open: `MenuBarExtra` window `onAppear`/`onDisappear` timing is not reliable enough to trust without a device. With `LiveValue`, a closed menu has at most `TrafficView` observing.
- A lazily built diagnostics share item: share-sheet threading needs checking with a compiler.
- Releasing keep-awake while connected but idle: the toggle says "while connected". This changes the policy (TopspotCore) and needs a decision.

## 4 · What to measure on devices

- SwiftUI body counts per minute with Instruments (SwiftUI template, View Body), for the Mac menu open and closed and the iPhone serving idle and busy, before and after builds.
- iPhone timer wakeups running with no client (Instruments Time Profiler or `sysdiagnose` power log). Check that the Live Activity never shows "not current" while waiting for a Mac, screen on and locked.
- First rates and the first demand report after a Mac authenticates. They must match a build without P2.5 within one sample.
- Mac `pmset -g assertions` during a session with keep-awake on. Drop below 20 % on battery or raise the thermal state, and confirm the Topspot assertion goes and returns.
- Pocket Mode low-battery exit after the app has been backgrounded and reopened.
- Pairing lockout text over a lockout that crosses minute boundaries. It must change within 1 s of each boundary, and the button must return within 1 s of the end. Check again after a manual clock change; a stale schedule is corrected at the next redraw of the screen.
