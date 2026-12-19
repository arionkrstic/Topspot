# W2 · Locked-screen trials · procedure, not results · 2026-12-19

Nothing below has been run. No trial, measurement or device observation exists for W2. This is the procedure for running the matrix in [the trial protocol](README.md) (steps 3 to 5) with the T1.2 analysis and W2.1 experiment types in `TopspotCore`. Record each run in a new `W2-run-<date>.md`, sanitized as the protocol requires. Keep raw traces private and out of this repository.

## Tools

| Tool | Where | Use |
|---|---|---|
| `TraceRecorder` | `Packages/TopspotCore/Sources/TopspotCore/Trace.swift` | Typed, redacted timeline on each end; exported as JSON Lines. |
| `LifecycleTracer` | `Topspot/iOS/LifecycleTracer.swift` | Records the phone's launch, foreground, background, locked, unlocked and terminated events. Observation only. |
| `RecoveryExperiment` | `Packages/TopspotCore/Sources/TopspotCore/RecoveryExperiment.swift` | The trial matrix. `RecoveryExperiment.matrix()` lists the 30-minute runs in order; `overnight(best:)` lists the 8-hour runs. `identifier` names each run's files. |
| `TraceAnalysis` | `Packages/TopspotCore/Sources/TopspotCore/TraceAnalysis.swift` | Parses both exports, aligns them, and reports outages, reconnect median and p95, first failing layer, time to first data, online time and malformed-line counts. |

## Prerequisites (open at the time of writing)

Do not start device runs until each is done and logged. Each is a blocker, not a step to skip.

1. The gateway records a `TraceRecorder` (status, `cellular`, `dataLinkReady`/`dataLinkFailed`, `path`, `resume`) and offers the same user-initiated JSON Lines export the Mac menu has.
2. `LifecycleTracer` is wired into the gateway app and its events go to that recorder.
3. Each `RecoveryExperiment.Strategy` variable has a build-time or debug-setting switch that is off by default, so one build can run every variant. Until a switch exists, its variant is "not run, not implemented".
4. A way to run `TraceAnalysis.analyze` on two exported files on the Mac (for example a small command-line target). It needs a `Package.swift` change outside this procedure's scope.
5. Both apps compiled on an Apple SDK and W1 passed on the same pair.

## Before every run

1. Record: commit, build variant, `RecoveryExperiment.identifier`, hardware family and OS of both devices, Low Power Mode, battery percentage, charging or not, phone temperature state as the OS reports it, Wi-Fi association (joined network or none), cellular conditions as the phone shows them, Bluetooth and Local Network permission state, Live Activity on or off.
2. Confirm Personal Hotspot is off on the phone. Record that you checked. If it is on, stop: the run is invalid.
3. USB cable disconnected unless the run is a USB run.
4. A passcode is set on the phone. Without one, iOS does not post the protected-data notifications and "locked" never appears in the trace; the run is then invalid for any lock lifecycle.
5. Place the phone face up on a hard surface in open air, within the agreed distance of the Mac. Never in a closed bag, pocket, drawer or case that traps heat, for any run.
6. Restart both apps so both traces start fresh. Start the Mac app first, then the phone app.

## During the run

1. Connect from the Mac in the mode the run names. Wait for Connected.
2. Start the workload for the lifecycle: none beyond the probe for `lockIdle`; a continuous download for `lockSustainedTraffic`; the burst schedule for `lockBursts`. Use only synthetic controlled endpoints. Use the same workload script and parameters across a variant and its control.
3. Enter the lifecycle: stay in the app (`foreground`); press Home or swipe up (`background`); press the side button and leave the screen off (`lock*`). Record the wall-clock time of the action in the run note, not in the trace.
4. Do not touch either device until the run's `duration` has passed, unless a stop rule applies.
5. At the end, unlock the phone only after noting whether the session was online before unlocking (from the Mac's menu and the workload's log). Then record whether unlock was needed to recover.

## Stop rules

Stop the run at once, disconnect from the Mac and record the reason if any of these happen:

- The phone shows a temperature warning or the OS reports a serious or critical thermal state.
- The phone or the Mac is below 20 % battery and not charging.
- Personal Hotspot turns on.
- Either app crashes or is terminated (record it; the run ends there and is censored).

A stopped run is reported with its reason and is not repeated more than once without a logged change.

## Export

1. Mac: menu → copy diagnostics trace. Save it outside the repository as `<identifier>-client.jsonl`.
2. Phone: the gateway's export (prerequisite 1). Save as `<identifier>-gateway.jsonl`.
3. Record the line counts. Do not edit either file. Do not commit them.

## Align

Each trace counts seconds from its own start on its own monotonic clock. Put gateway times on the client timeline with one offset:

1. `TraceAnalysis.estimateOffset(client:gateway:kind: "dataLinkReady", value: "peerWiFi")` for peer Wi-Fi runs (`"bluetooth"` or `"usb"` for those modes). It returns client time minus gateway time of the first link establishment both sides recorded.
2. The two events are at least one link latency apart, so the offset carries that uncertainty. Record the offset and state the uncertainty as "about one link round trip, not measured" unless you measured it.
3. If no shared event exists, the run cannot be aligned. Analyze the client trace alone and report first-failing-layer results as unknown.

## Analyze

Call `TraceAnalysis.analyze(client:gateway:options:)` with:

- `gatewayOffset`: the estimate above.
- `observationEnd`: the client time at which the run's `duration` ended, so post-run handling is excluded.
- `failureLookback`: 10 s (default). Report it.
- `firstDataKinds`: `["resume"]` (default). Report it. A `resume` with zero streams is not data.
- `minimumSamplesForP95`: 20 (default). Below 20 recovered outages report minimum and maximum, not p95.

Report from the result: outage count, recovered count, censored count (stopped by the user or still out at the end), each outage's start, duration, end reason, first failing layer and the phone's lifecycle at its start, reconnect median and p95 or range, time to first data, total online time over observed time, and both files' malformed and out-of-order line counts. Percentile method: nearest rank, ceil(0.95 n); median is the mean of the two middle values for even n.

A non-zero malformed count is reported, not hidden. If more than 1 % of lines are malformed, treat the run as unreliable and say so.

## Pass and fail per run

A run is reported, not "passed", unless all of these hold:

- Personal Hotspot was off throughout.
- No status showed Connected while the workload saw no response (no false online state). Check the workload log against the online intervals.
- Every outage the analysis found has a first-failing-layer value; `unknown` and `ambiguous` are recorded as such, never guessed.
- Recovery happened without unlock, or the note says unlock was needed.

A variant improves on its control only if the same lifecycle and duration were used, the variant changed exactly one variable (`RecoveryExperiment.validate()` does not throw), and the difference holds across repeated runs. With fewer than 20 outages per side, compare ranges, not percentiles, and say the sample is small.

## Order

1. `RecoveryExperiment.matrix()`: the five 30-minute controls, then every variant under every lifecycle, in the listed order. Repeat a control at the start of each test day.
2. Pick the best valid variants from step 1 by recovery without unlock, then reconnect time, then online time. Record why.
3. `RecoveryExperiment.overnight(best:)`: control and each pick, 8-hour lock idle and a separate burst run, overnight, ventilated, on a hard surface, never in a bag.
4. Mark every combination not run with the reason (not implemented, thermal stop, device unavailable).

## Rollback

Every variant switch defaults off. If a variant causes thermal warnings, excess battery drain or a false online state, turn it off, record it as rejected with the reason, and do not ship it.
