# Evidence tools · topspot-trace · 2026-12-19

`topspot-trace` turns the two redacted trace exports of one W2 trial into a Markdown report or a CSV, and pools several trials' CSVs into a summary. It is a thin command over `TraceReport` and `TraceAnalysis` in `TopspotCore`, so all of its logic is covered by `swift test`. Its logic has run in Linux CI since c3e001c (`TraceReportTests`; one wrong assertion there was fixed in 0e4da69, whose run passed). Nobody has yet run the command itself on real exports, so check it once on synthetic traces before the first W2 trial.

## Build and run

Needs a Swift 6.2 toolchain (Xcode on macOS, or the swift.org toolchain or `swift:6.2-noble` container on Linux). The package resolves swift-crypto for its other targets; this tool links only `TopspotCore` and Foundation.

```sh
swift build --package-path Packages/TopspotCore --product topspot-trace -c release
BIN="$(swift build --package-path Packages/TopspotCore -c release --show-bin-path)/topspot-trace"
"$BIN" help
```

`swift run --package-path Packages/TopspotCore topspot-trace analyze ...` works too, but prints build output first; use the binary when redirecting to a file.

## Commands

```sh
topspot-trace analyze --mac FILE --phone FILE [--offset SECONDS] [--end SECONDS] \
                      [--variant NAME] [--lifecycle NAME] [--format markdown|csv]
topspot-trace summarize FILE...
topspot-trace help
```

- `analyze` reads one trial: `--mac` is the Mac (client) export, `--phone` the iPhone (gateway) export, both JSON Lines from `TraceRecorder.exportJSONLines`. It prints a Markdown report (default) or, with `--format csv`, one `trial` row and one `outage` row per outage under a fixed header.
- `--offset` is the seconds added to iPhone times. Without it, the offset is estimated from the first `dataLinkReady` that both traces record for the same transport (Mac time minus iPhone time), as the procedure's Align step 1 describes. With no shared event, the Mac trace is analyzed alone and the report says so (Align step 3).
- `--end` is the end of observation on the Mac timeline: the Mac time at which the run's `duration` ended. Without it, the last Mac entry is used.
- `--variant` is one of `control`, `hb5`, `hb15`, `hb30`, `hb60`, `listener`, `rediscovery`, `bleTrigger`, `warmSession` (the `RecoveryExperiment.Strategy` tokens). `--lifecycle` is one of `foreground`, `background`, `lockIdle`, `lockSustainedTraffic`, `lockBursts`. Anything else is refused, so labels cannot carry free text. Omitted labels print as `unspecified`.
- `summarize` reads CSV files written by `analyze --format csv`, one file per trial, groups them by lifecycle and variant, and prints one Markdown summary.

Options also accept `--name=value`. Exit status: 0 done, 64 usage error, 65 unusable data (a Mac trace with no usable entries, or a CSV that fails its checks), 66 a file could not be read.

## What it reads and writes

- It reads only the files named on the command line, each at most once, as UTF-8 text up to 64 MiB. It refuses directories.
- It writes the report to standard output and errors and warnings to standard error. It writes no files, keeps no state and makes no network connections.
- The report holds only times (three decimals), counts, the fixed event kinds and values the recorder writes, and the typed labels above. It never prints file names, paths, dates or raw lines.

## What it refuses

Every input trace line is screened before analysis, as defence in depth behind the recorder's typed events. A line is refused, counted by reason in the report and never shown when, either as written or after JSON unescaping, it:

- looks like an IPv4 or IPv6 address (`ipAddress`), a dotted host name or e-mail domain (`hostname`), a UUID (`uuid`), a MAC address (`macAddress`) or a hex run of 12 or more characters with a letter in it (`longHexIdentifier`);
- has a kind that is not a short ASCII identifier, or a value longer than 96 characters or with characters other than ASCII letters, digits, space and `().,/+_-` (`unexpectedText`).

A refused line is a warning that the export was not made by the recorder as expected: check how it was made, keep it private and never commit it. Refused and malformed lines both count towards the procedure's 1 % reliability rule, which the report applies per file. Patterns cannot recognise a bare device name without dots; the recorder never writes free text, which is the primary protection.

`summarize` is strict: a wrong header, an unknown label, a number that is not plain decimal text, inconsistent counts or a line matching the patterns above stops it with exit 65 and the file and line number, never the line itself.

## Statistics

As D14 and the procedure require: reconnect and first-data times use the nearest-rank method on the sorted sample (p95 is the value at rank ceil(0.95 n); the median is the mean of the two middle values for even n), and are reported only at 20 or more samples. Below 20, only the sample count and the range (minimum to maximum) are printed. Pooling uses the CSVs' millisecond values. A variant is compared only with a `control` under the same lifecycle; the summary notes a variant without one, and small samples on either side.

## How it plugs into W2

Follow [the W2 procedure](W2-lock-trial-procedure.md). Per run, after Export:

```sh
ID=W2-lockIdle-hb15-1800s   # RecoveryExperiment.identifier
"$BIN" analyze --mac "$ID-client.jsonl" --phone "$ID-gateway.jsonl" \
  --variant hb15 --lifecycle lockIdle --end 1830.0 > "$ID-report.md"
"$BIN" analyze --mac "$ID-client.jsonl" --phone "$ID-gateway.jsonl" \
  --variant hb15 --lifecycle lockIdle --end 1830.0 --format csv > "$ID.csv"
```

Keep the raw `.jsonl` files private, outside the repository. Review the Markdown report before pasting it into the run's sheet (`evidence/runs/YYYY-MM-DD-<run identifier>.md`) with the run note (commit, devices by hardware family, settings, stop rules met). Across runs, pool the CSVs of one lifecycle, its control and its variants:

```sh
"$BIN" summarize W2-lockIdle-control-1800s.csv W2-lockIdle-hb15-1800s.csv ...
```
