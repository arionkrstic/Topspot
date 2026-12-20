# Hardware validation · protocol, not results

**Current status:** [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md). Prior owner-observed direct SOCKS/HTTPS through a phone is not a system-wide device run for this revision. No such run is claimed below.

This protocol does not record a passing system-routing device trial. File sanitized summaries as `evidence/runs/YYYY-MM-DD-<id>.md` from [the templates](#how-to-file-evidence). Keep raw traces private. No device names, network identifiers, destinations, keys or personal paths.

## Control acceptance before proxy trials

On each supported client, verify every data mode starts via BLE. With BLE denied, no new proxy may open, even over an authorized cable. Capture redacted event ordering for pairing, settings, mode proposal, peer acknowledgement and data readiness. Interrupt each step. Require no mode change without agreement, bounded recovery, local Stop and revocation. Verify that charging does not select USB and that Auto starts on peer Wi-Fi. Force Wi-Fi loss and sustained negligible demand separately: prove application bytes cross BLE, confirm closure of the old Wi-Fi stream and verify promotion under renewed demand. Record unavailable data separately from control failure.

## Trial procedure

1. Record commit, approved build variant, hardware family, OS, settings, lifecycle, USB, radio permissions, Low Power Mode, infrastructure association, cellular conditions, battery, temperature and workload. Use matching starts and an idle control. Keep the phone ventilated. Stop on thermal warnings. Never stress a closed bag.
2. Confirm Personal Hotspot is disabled throughout. Remove alternative routes for isolated link tests. Verify local path and cellular egress independently. Use synthetic controlled endpoints, local bidirectional throughput tests, DNS, IPv4/IPv6, HTTPS download, SSH, long-lived SSE/agent traffic and expiring UDP/QUIC workloads. Distinguish link-only from Internet tests.
3. Synchronize event markers, log monotonic offsets on each side, and record last good ACK and first successful response. Track app or extension lifecycle, listener, browser, connection, radio path, cellular availability, flow age, queue occupancy, BLE credits and retries. Label unknown gaps unknown. Check both peers and an independent endpoint.
4. Repeat 30-minute controls for foreground, background, genuine lock idle, sustained and burst traffic. Vary one factor at a time: low power, joined versus unjoined Wi-Fi, range loss/return, Live Activity on/off. Separately test force-quit, OS termination, restart and reboot. Record whether unlock was necessary and which streams lived.
5. Compare no extra heartbeat with 5, 15, 30 and 60 s intervals, then listener recreation, selective rediscovery, BLE-triggered setup and warm authenticated sessions separately. Reject variants that rely on impermissible background use. Repeat the best valid configurations overnight including an 8-hour low-demand lock test and a separate burst run. Mark unsupported combinations not run with reason.
6. Compare fixed BLE, peer Wi-Fi, USB and Auto under identical workloads. Cross each with actual lock, foreground and Pocket Mode where meaningful. Separate charging from battery discharge; report energy per GB only with adequate instrumentation. Never infer phone battery savings from a charging cable.

## Acceptance record

| Gate | Evidence required |
|---|---|
| A1 / L1 | Pinned graph, build logs, permitted host, denied capabilities, baseline controls or explicit blockers. |
| N1 / W1 / W2 | Hotspot-off proof, path and egress, lock timeline, recovery without unlock vs assisted, no false online state. |
| S1 / B1 / B2 | Auth and revocation negatives, both directions, real BLE traffic or control-only label, bounded stalled queues. |
| M1 / D1 / U1 | Ordered payload equality, no duplicate application bytes, UDP expiry, fake-clock decision trace, cable attach/detach and rollback. |
| R1 / P1 / I1 | Route, DNS, proxy and assertion diffs after crash and sleep, brightness restoration, stale UI, stop and thermal tests. |
| Q1 / X1 / X2 | Per-mode release limits; independent iPad isolation and fairness or experimental alternative results if pursued. |

For each run report attempts, failures and timeouts, sample count, p50/p95 RTT, throughput by direction, queue delay, loss, CPU, peak memory, interruption and reconnect durations, battery percentage points/hour and measured energy/GB if available. Record units, timing definitions, censored outages, failed cases and uncertainty. Small samples need raw ranges, not confident percentile claims. End with verdict, blocker, next experiment and rollback.

## How to file evidence

Result sheets are templates to copy, one per trial family. They hold no results.

| Trial | Procedure | Template |
|---|---|---|
| First build on a Mac (N1) | [APPSTORE.md checklist](../docs/APPSTORE.md#first-build-on-a-mac--checklist) | [N1-first-build.md](templates/N1-first-build.md) |
| W1 first demonstration | [W1 procedure](W1-first-demo-procedure.md) | [W1-first-demo.md](templates/W1-first-demo.md) |
| W2 locked-screen run, one sheet per run | [W2 procedure](W2-lock-trial-procedure.md), [topspot-trace](tools.md) | [W2-lock-run.md](templates/W2-lock-run.md) |
| LT1–LT7 link trials (W1.2) | [LINKS.md](../docs/LINKS.md#device-trials) | [LT-link-trials.md](templates/LT-link-trials.md) |
| U1 USB trials | [USB.md](../docs/USB.md#trials-still-owed-readme-u11) | [U1-usb-trials.md](templates/U1-usb-trials.md) |
| Security device checks, gaps 1, 2, 3, 4, 7, 8, 11 | [SECURITY.md](../docs/SECURITY.md#before-release) | [S1-security-device-checks.md](templates/S1-security-device-checks.md) |
| B2.2 BLE throughput and grant overhead | README B1.2, B2.2 and this page | [B2.2-ble-throughput.md](templates/B2.2-ble-throughput.md) |

1. Copy the template to `evidence/runs/YYYY-MM-DD-<id>.md`: the UTC date of the run and the template's identifier (`W1`, `LT`, `U1`, `S1`, `B2.2`, `N1-first-build`), or for W2 the run's `RecoveryExperiment.identifier` (`evidence/runs/YYYY-MM-DD-W2-lockIdle-hb15-1800s.md`). Add `-2`, `-3` for a repeat on the same day.
2. Fill in every field. Write `not run (reason)` or `unknown` rather than leaving a gap, and never a value you did not observe. A failed, stopped or partial run is filed too.
3. Commit only the sheet and, for W2, the reviewed `topspot-trace` CSV beside it. Raw trace exports (`.jsonl`), packet or BLE captures, screenshots, build logs, Console output and signing files stay private, outside the repository. Record line counts, not contents.
4. Redact before committing. Remove device names, serial numbers, UDIDs, ECIDs, usbmuxd device IDs, Bluetooth identifiers and MAC addresses; IP addresses of any kind, host names, URLs, the controlled endpoint's name and network names; team IDs, real bundle IDs, Apple IDs and profile names; personal paths (write `<home>`, `<repo>`, `<derived>`); pairing codes, keys, handshake bytes, TXT tags and Keychain contents; browsing history, destinations and payloads. Keep interface names (`awdl0`, `en0`), model families and OS versions. Describe devices by model, never by name.
5. Screen the sheet, then read every hit: `grep -nE '([0-9]{1,3}\.){3}[0-9]{1,3}|fe80:|([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-|[0-9A-Fa-f]{12,}|/Users/|/home/|@' evidence/runs/<file>`. The loopback `127.0.0.1:17890` from the procedures may stay. Use short commit IDs. The screen is a check, not proof; a name without dots or digits passes it.
6. Append the sheet's engineering record to `agents/WORKLOG.md` and its Progress line to `README.md` in the same commit, as [AGENTS.md](../AGENTS.md) requires.
