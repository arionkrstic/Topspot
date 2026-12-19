# W2 · Locked-screen trials · procedure, not results · 2026-12-19

Nothing below has been run. No trial, measurement or device observation exists for W2. This is the procedure for running the matrix in [the trial protocol](README.md) (steps 3 to 5) with the T1.2 analysis and W2.1 experiment types in `TopspotCore`. Record each run in `evidence/runs/YYYY-MM-DD-<run identifier>.md` from [the W2 template](templates/W2-lock-run.md), sanitized as the protocol requires. Keep raw traces private and out of this repository.

## Tools

| Tool | Where | Use |
|---|---|---|
| `TraceRecorder` | `Packages/TopspotCore/Sources/TopspotCore/Trace.swift` | Typed, redacted timeline on each end; exported as JSON Lines. |
| `LifecycleTracer` | `Topspot/iOS/LifecycleTracer.swift` | Records the phone's launch, foreground, background, locked, unlocked and terminated events. Observation only. |
| `RecoveryExperiment` | `Packages/TopspotCore/Sources/TopspotCore/RecoveryExperiment.swift` | The trial matrix. `RecoveryExperiment.matrix()` lists the 30-minute runs in order; `overnight(best:)` lists the 8-hour runs. `identifier` names each run's files. |
| `TraceAnalysis` | `Packages/TopspotCore/Sources/TopspotCore/TraceAnalysis.swift` | Parses both exports, aligns them, and reports outages, reconnect median and p95, first failing layer, time to first data, online time and malformed-line counts. |
| `topspot-trace` | `Packages/TopspotCore/Sources/topspot-trace/` | Runs `TraceAnalysis` on two exports and writes the Markdown report and CSV; pools CSVs per variant. See [tools.md](tools.md). |

## Prerequisites (open at the time of writing)

Do not start device runs until each is done and logged. Each is a blocker, not a step to skip.

1. The gateway records a `TraceRecorder` (status, `cellular`, `dataLinkReady`/`dataLinkFailed`, `path`, `resume`) and offers the same user-initiated JSON Lines export the Mac menu has. Done in source 2026-12-19 (I1), not yet compiled.
2. `LifecycleTracer` is wired into the gateway app and its events go to that recorder. Done in source 2026-12-19 (I1), not yet compiled.
3. Each `RecoveryExperiment.Strategy` variable has a build-time or debug-setting switch that is off by default, so one build can run every variant. Until a switch exists, its variant is "not run, not implemented". Switches written in source 2026-12-19 (W2.3), not yet compiled: `RecoverySettings` in `TopspotCore`, set per run with the debug-only `TopspotRecoveryVariant` setting on both devices ([RECOVERY.md](../docs/RECOVERY.md)). Still to do: apply the app edits in RECOVERY.md, build, and check that both traces start with the same `recovery` label. The [variant switches](#variant-switches) table says which variants can run.
4. A way to run `TraceAnalysis.analyze` on two exported files on the Mac: `topspot-trace` (T1, 2026-12-19); see [tools.md](tools.md). Its logic (`TraceReport`, `TraceAnalysis`) passes Linux CI (`TraceReportTests` from c3e001c, fixed and passing at 0e4da69); still to do: build the command on the Mac and run it once on two synthetic exports.
5. Both apps compiled on an Apple SDK and W1 passed on the same pair.

### Variant switches

Set the label on both apps before launch. Each trace records it as a `recovery` entry at session start; a run whose two labels differ, or differ from the run's `RecoveryExperiment.identifier`, is invalid.

| Variant | Label | Switch | State 2026-12-19 |
|---|---|---|---|
| Control | `control` | Default; no setting | Runnable once prerequisites 1–5 hold |
| Heartbeat 5, 15, 30, 60 s | `hb5`, `hb15`, `hb30`, `hb60` | `RecoverySettings.heartbeat`; Mac `SessionMachine` pings over sealed BLE control and declares loss after 3 silent intervals | Core logic written; needs app edit 2 |
| Listener recreation | `listener` | `recreateListenerOnConfirmedFailure`; Mac keeps one peer Wi-Fi listener per control session | Wired in source (app edit 4 and `PeerWiFiListener.acceptNext()`), not yet compiled |
| Selective rediscovery | `rediscovery` | `selectiveRediscovery`; Mac reconnects BLE control to the last authenticated peripheral, scanning after 10 s | Plan written; needs app edit 3 |
| BLE-triggered reconnection | `bleTrigger` | `bleTriggeredReconnection`; the first advert after each authentication restarts data reconnection | Core logic written; needs app edit 2 |
| Warm authenticated session | `warmSession` | Flag only; the debug setting refuses it | Not run, not implemented: needs session resumption in `TopspotSecurity` and a security review |

Edit numbers are those in [RECOVERY.md](../docs/RECOVERY.md#app-edits-for-the-integrator). Both apps also need edit 1 (read the setting), and the iPhone needs edit 5 (record the label). Until a variant's edits are applied and built, mark it "not run, not implemented".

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

1. Mac: menu → Copy diagnostics. Save it outside the repository as `<identifier>-client.jsonl`.
2. Phone: Diagnostics → Share diagnostics in the gateway app (prerequisite 1). Save as `<identifier>-gateway.jsonl`.
3. Record the line counts. Do not edit either file. Do not commit them.

## Align

Each trace counts seconds from its own start on its own monotonic clock. Put gateway times on the client timeline with one offset:

1. `TraceAnalysis.estimateOffset(client:gateway:kind: "dataLinkReady", value: "peerWiFi")` for peer Wi-Fi runs (`"bluetooth"` or `"usb"` for those modes). It returns client time minus gateway time of the first link establishment both sides recorded.
2. The two events are at least one link latency apart, so the offset carries that uncertainty. Record the offset and state the uncertainty as "about one link round trip, not measured" unless you measured it.
3. If no shared event exists, the run cannot be aligned. Analyze the client trace alone and report first-failing-layer results as unknown.

## Analyze

Run [`topspot-trace`](tools.md) on the two exports. It screens both files, aligns them as above (estimated offset unless `--offset` is given), calls `TraceAnalysis.analyze(client:gateway:options:)` and prints the report. Write both forms, outside the repository until reviewed:

```sh
topspot-trace analyze --mac <identifier>-client.jsonl --phone <identifier>-gateway.jsonl \
  --variant <strategy token> --lifecycle <lifecycle> --end <seconds> > <identifier>-report.md
topspot-trace analyze ... --format csv > <identifier>.csv
```

- `--variant` and `--lifecycle`: the run's `RecoveryExperiment` strategy token and lifecycle. Only valid single-variable variants are accepted.
- `--end`: the client time at which the run's `duration` ended, so post-run handling is excluded (`observationEnd`).
- `--offset`: only when the offset was measured or estimated another way; record why.
- Fixed by the tool and printed in the report's Method section: `failureLookback` 10 s, `firstDataKinds` `["resume"]` (a `resume` with zero streams is not data), `minimumSamplesForP95` 20.

The report gives: outage count, recovered count, censored count (stopped by the user or still out at the end), each outage's start, end, duration, end reason, first failing layer with the event that decided it and the phone's lifecycle at its start, reconnect and time-to-first-data statistics, total online time over observed time, the offset and how it was obtained, and each file's line, refused, malformed and out-of-order counts. Percentile method: nearest rank, ceil(0.95 n); median is the mean of the two middle values for even n. As D14 requires, below 20 samples it prints only the count and the range, never a median or p95.

A non-zero malformed or refused count is reported, not hidden. A refused line looked like an address, host name, UUID, MAC address or long hex identifier, or held text the recorder never writes: stop, find out how the export was made, and keep the file out of the repository. If more than 1 % of a file's lines are malformed or refused, the report marks the run unreliable; say so in the run note.

Review the Markdown before pasting it into the run's sheet. To compare a variant with its control, pool their CSVs with `topspot-trace summarize <files>`; it groups by lifecycle and variant, applies the same 20-sample rule, and notes variants without a matching control.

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
