# Hardware validation · protocol, not results

No Topspot device runs recorded. Use `ID-run.md` for sanitized summaries. Keep raw traces private. No device names, network identifiers, destinations, keys or personal paths.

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
