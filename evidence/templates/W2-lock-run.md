# W2 · Locked-screen trial · one run · result sheet

> Template, not a result. One sheet per run. Copy to `evidence/runs/YYYY-MM-DD-<identifier>.md`, where `<identifier>` is the run's `RecoveryExperiment.identifier` (for example `W2-lockIdle-hb15-1800s`); add `-2`, `-3` for a repeat on the same day. Procedure: [W2 locked-screen trials](../W2-lock-trial-procedure.md); tool: [topspot-trace](../tools.md). Write only what you observed; use `not run (reason)` or `unknown` where you have no value. Delete these quoted lines. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.

## Run

| Field | Value |
|---|---|
| `RecoveryExperiment.identifier` | `W2-<lifecycle>-<token>-<seconds>s` |
| Variant label (`--variant`) | `control` / `hb5` / `hb15` / `hb30` / `hb60` / `listener` / `rediscovery` / `bleTrigger` |
| Lifecycle (`--lifecycle`) | `foreground` / `background` / `lockIdle` / `lockSustainedTraffic` / `lockBursts` |
| Duration | 1800 s (matrix) / 28800 s (overnight) / other: … |
| Matrix position | `matrix()` index … / `overnight(best:)` index … / repeat of control at start of day |
| Date (UTC) and test day number | |
| Operator | role only |
| Build commit (both apps) | |
| Data-link wire label (`SecureDataLink.label`) and `ControlCodec.version` at that commit | |
| Build variant | Debug (variant switches are compiled out of Release) |
| `TopspotRecoveryVariant` set on Mac / iPhone | label on Mac: … ; label on iPhone: … |
| Mac | model family and chip, macOS version and build |
| iPhone | model, iOS version and build |
| Data mode | Auto / Peer Wi-Fi only / Bluetooth only / USB only |

## Prerequisites (procedure section "Prerequisites")

The procedure says not to start device runs until each is done and logged.

| # | Prerequisite | Done, with the log entry date |
|---|---|---|
| 1 | Gateway `TraceRecorder` with user-initiated JSON Lines export | |
| 2 | `LifecycleTracer` wired into the gateway | |
| 3 | This variant's switch applied and built (see "Variant switches"); both traces start with the same `recovery` label | |
| 4 | `topspot-trace` built on the Mac and run once on two synthetic exports | |
| 5 | Both apps compiled on an Apple SDK and W1 passed on the same pair | W1 sheet: `evidence/runs/…` |

## Before the run (procedure section "Before every run")

| Item | Mac | iPhone |
|---|---|---|
| Low Power Mode | | |
| Battery % and charging | | |
| Thermal state as the OS reports it | — | |
| Wi-Fi association (joined network: none / some, no name) | | |
| Cellular conditions as the phone shows them | — | |
| Bluetooth and Local Network permission | | |
| Live Activity | — | on / off |
| Personal Hotspot checked off | — | yes (no: stop, run invalid) |
| USB cable | disconnected / connected (USB run only) | |
| Passcode set on the phone | — | yes (no: run invalid for any lock lifecycle) |
| Placement | — | face up, hard surface, open air, distance to Mac: … m |
| Both apps restarted, Mac first, then phone | | |

## During the run (procedure section "During the run")

| Item | Value |
|---|---|
| Workload | none beyond probe / continuous download / burst schedule; script name and parameters (no host or URL) |
| Same workload script and parameters as this variant's control | yes / no |
| Wall-clock time of the lifecycle action, in this note only | |
| Devices touched before `duration` ended | no / yes (why: stop rule …) |
| Online before unlocking (Mac menu and workload log) | yes / no / unknown |
| Unlock needed to recover | yes / no |

## Stop rules (procedure section "Stop rules")

| Rule | Triggered |
|---|---|
| Phone temperature warning, or serious or critical thermal state | no / yes at … s |
| Phone or Mac below 20 % and not charging | no / yes |
| Personal Hotspot turned on | no / yes |
| Either app crashed or was terminated (run censored) | no / yes |
| Stopped run: reason, and whether this is its one permitted repeat after a logged change | |

## Export and alignment (procedure sections "Export" and "Align")

| Item | Value |
|---|---|
| Mac export `<identifier>-client.jsonl`: line count | |
| iPhone export `<identifier>-gateway.jsonl`: line count | |
| Both files unedited and kept outside the repository | yes |
| `recovery` label in each trace, and equal to the identifier's token | Mac: … iPhone: … equal: yes / no (no makes the run invalid) |
| Offset (client minus gateway), seconds | |
| How it was obtained | estimated from first shared `dataLinkReady` (`peerWiFi` / `bluetooth` / `usb`) / `--offset` given because … / no shared event: client trace analysed alone, first failing layer unknown |
| Offset uncertainty | "about one link round trip, not measured" unless measured: … |
| `--end` (client time when `duration` ended) | |

## Analysis (procedure section "Analyze")

Commands run (identifier and numbers only, no paths):

```sh
topspot-trace analyze --mac <identifier>-client.jsonl --phone <identifier>-gateway.jsonl \
  --variant <token> --lifecycle <lifecycle> --end <seconds> > <identifier>-report.md
topspot-trace analyze ... --format csv > <identifier>.csv
```

| Report figure | Value |
|---|---|
| Outages / recovered / censored | |
| Reconnect: count and range (median and p95 only at 20 or more samples) | |
| Time to first data: count and range (median and p95 only at 20 or more samples) | |
| Online time / observed time | |
| First failing layer per outage (`unknown` and `ambiguous` kept as such) | |
| Mac file: lines, refused (by reason), malformed, out of order | |
| iPhone file: lines, refused (by reason), malformed, out of order | |
| Report marks the run unreliable (over 1 % malformed or refused in a file) | yes / no |

Any refused line: stop, find out how the export was made, keep the file private, and say here what you found.

Reviewed topspot-trace Markdown report, pasted unchanged after review:

```text

```

## Pass and fail (procedure section "Pass and fail per run")

The procedure reports a run, not "passed", unless all of these hold (copied as of 2026-12-19):

| Condition (copied) | Holds | Evidence |
|---|---|---|
| Personal Hotspot was off throughout. | | |
| No status showed Connected while the workload saw no response (no false online state). Check the workload log against the online intervals. | | |
| Every outage the analysis found has a first-failing-layer value; `unknown` and `ambiguous` are recorded as such, never guessed. | | |
| Recovery happened without unlock, or the note says unlock was needed. | | |

Comparison with the control (only when this run is a variant): same lifecycle and duration as the control, exactly one variable changed (`RecoveryExperiment.validate()` does not throw), difference holds across repeated runs; under 20 outages per side, ranges only and "small sample" stated.

| Field | Value |
|---|---|
| Result | reported / passed (all four hold) / invalid (why) / censored (why) |
| Control sheet(s) compared, if a variant | |
| Blocker | |
| Next experiment | next `matrix()` entry, or … |
| Rollback | switch off by removing `TopspotRecoveryVariant` on both devices; if the variant caused thermal warnings, excess drain or a false online state, record it as rejected with the reason |

## Attached files

| File | What it is | Reviewed |
|---|---|---|
| `evidence/runs/YYYY-MM-DD-<identifier>.csv` (optional) | `topspot-trace analyze --format csv` output, for `summarize` pooling | |

Never commit the `.jsonl` exports, workload logs with hosts, screenshots or raw Console output; the procedure keeps raw traces private.

## Redaction checklist

- [ ] No device names, serial numbers, UDIDs, Bluetooth identifiers or MAC addresses.
- [ ] No IP addresses, host names, URLs, the controlled endpoint's name or network names.
- [ ] No personal paths: file names appear as `<identifier>-client.jsonl`, never with a directory.
- [ ] The pasted report has no file names, paths, dates or raw lines (topspot-trace prints none; check anyway).
- [ ] Wall-clock times appear only in this note, never inside the trace.
- [ ] Screen run on this file and the CSV (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

```markdown
## YYYY-MM-DD · W2 · <owner> · <branch> · active
- Work: Ran W2 trial <identifier> (variant <token>, lifecycle <lifecycle>, <duration> s) at <commit>; filed evidence/runs/YYYY-MM-DD-<identifier>.md.
- Evidence: Outages <n> (recovered <n>, censored <n>); reconnect <count, range>; online <x> of <y> s; first failing layers <…>; refused/malformed <counts>; unlock needed <yes/no>; result <reported/passed/invalid/censored>.
- Blockers: <none, or stop rule, missing prerequisite, unaligned traces>.
- Next: <next RecoveryExperiment identifier>; rollback <…>.
```

```markdown
- YYYY-MM-DD · W2 — <One factual sentence: which run, what the trace showed, whether unlock was needed>.
```
