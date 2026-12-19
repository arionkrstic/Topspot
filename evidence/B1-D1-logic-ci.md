# B1 · B2 · D1 · S1 · TopspotCore logic tests on Linux CI · 2026-12-19

**Category:** compilation and unit tests of platform-independent logic. **Not** Apple SDK compilation, simulator, integration or hardware evidence.

- Environment: GitHub Actions `ubuntu-latest`, container `swift:6.2-noble`, Swift 6.2.4. Workflow `.github/workflows/topspot-core.yml`.
- Command: `swift test --package-path Packages/TopspotCore`.
- Branch: `claude/topspot-foundation-yctv24`.

| Commit | Run | Result |
|---|---|---|
| 1f44616 | 50429556076 | Test target failed to compile (missing `import Foundation` in test helpers). 0 tests run. |
| bb76453 | 50429707818 | 53 tests, 0 failures. |
| ee6855b | 50430021463 | 62 tests, 0 failures (adds BLE framing). |
| 36af2bb | see Actions | 77 tests, 0 failures (adds gateway machine). |
| 5e870fd | 50430452595 | 81 tests, 0 failures (adds session driver). |
| b6bed3e | 50432738617 | 93 tests, 0 failures (adds swift-crypto 3.15.1, Noise KK vectors, pairing). |
| ddb805d | 50433110586 | 102 tests, 0 failures (adds encrypted control channel and control-plane simulation). |
| 0d946e4 | 50433358910 | 109 tests, 0 failures (adds data-link binding and sealed records). |
| 25afd47 | see Actions | 116 tests, 0 failures (adds pairing window and confirmation flow). |
| b435dc3 | see Actions | 122 tests, 0 failures (device store, path classifier). |
| ee0851e | 50434311754 | 127 tests, 0 failures (secure stream session). |
| 87f0f81 | 50434680761 | 132 tests, 0 failures (status wording, pairing messages). |
| 0a9d85d | 50434939108 | 133 tests, 0 failures (gateway clientPaired). App sources and the SOCKS5 change in 0b9f775 are outside this workflow and uncompiled. |
| 4642c14 | 50435481490 | Passed; count not recorded (adds `ResumeRecord`). |
| b32e9fa | 50435982099 | 141 tests, 0 failures (trace recorder, keep-awake policy, Live Activity throttle). |
| 1bc06d9 | 50437955385 | 219 tests, 0 failures (first compile of parallel workers' BLE flow control, transport coordinator, trace analysis and route journal). |
| cf34447 | 50440172082 | 261 tests, 0 failures (fuzz and adversarial tests, demand meter, driver through the coordinator). |
| c3e001c | 50442417523 | 338 tests, 1 failure: a `TraceReportTests` assertion that checked for the wrong text, fixed in 0e4da69. |
| 0e4da69 | 50442716478 | Passed; count not recorded (peer Wi-Fi candidates, path classifier scope rules). |
| 58e0bc5, a7f787e, 4109208 | not recorded | No CI result for the soak tests (D19), key confirmation (D20) or the N1 spec commit is recorded in the work log yet. |

What this shows: the session, gateway, policy, backoff, codec and framing logic compile with Swift 6.2.4 and behave as the tests assert, using deterministic clocks and jitter. Tests were written alongside the code without a local compiler, not run red first; no mutation check yet.

The control-plane simulation runs the real driver, gateway, Noise channel and BLE framing in one process; it is a simulated transport test, not radio evidence.

What it does not show: `TopspotBluetooth` (CoreBluetooth) and `TopspotNetwork` (Network.framework) build empty on Linux because of `canImport`, so neither has ever been compiled, and the apps under `Topspot/` and `Topspot.yml` are outside this workflow. No radio, AWDL, USB, lifecycle, energy or lock behavior was exercised. Rows after 0a9d85d are copied from the run IDs and counts recorded in [the work log](../agents/WORKLOG.md); "count not recorded" means the log says only that the run passed.

Reproduce on any host with Swift 5.9 or newer: `swift test --package-path Packages/TopspotCore`.
