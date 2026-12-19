# R10 · One-sided BLE data close · 2026-12-19

**Open.** Run an authorized foreground trial before changing the wire protocol. Evidence below is from baseline `7e29f63`, Swift 6.2 on Linux, not either Apple app running on a device.

## Reproduction

In a detached baseline checkout, use the `DriverPairSoakTests` `DuoWorld` fixture with seed `0xB1_E0`, `quiet = true`, profile 0, and no USB cable. Start in Bluetooth only; advance the simulated clock to 10 s and verify both ends are online on the same BLE data link. Use separate runs:

| Event | Expected | Observed after 11 simulated seconds (10 s proposal deadline + 1 s) |
|---|---|---|
| Select Auto, advance to 12 s, verify BLE remains active, then select USB only. | The phone stops serving the retired BLE path; no USB or wireless fallback. | Mac retired BLE; phone still served it. |
| Call `phoneLinkFailed(.bluetooth)` twice before any replacement binds. | Mac stops reporting Internet on the old generation. It may already be online on a new path if both ends bound it. | Mac still reported Internet on the old generation; the phone had no matching endpoint. |

Authenticated BLE control stayed up in both. These expected-red assertions belong in an isolated experiment, not the passing suite. A separate passing fixture (`testManualReconnectFencesDuplicateOldBLEEndCallbacks`) shows an explicit reconnect fences delayed and duplicate old-endpoint callbacks and an old cellular report. It is not automatic recovery.

The driver fixture omits the data watchdog. In a separate in-memory test with production `Mux` and the app’s BLE `RecordByteStream` factory, an unresponsive endpoint with an open stream triggered suspension and the current endpoint’s close callback after **30.000 s** on one run. Defaults: ping every 10 s, fail after more than 30 s without an incoming data-mux frame. Tick alignment can take close to 40 s; there is no timing claim for a suspended phone.

## First hardware gate

First pass the signed foreground [W1 demonstration](W1-first-demo-procedure.md) on matching builds: with Personal Hotspot off, USB unplugged and no shared access point, verify a digest-matching transfer through Topspot’s loopback SOCKS proxy, independently confirm the peer interface and cellular egress for that transfer, and verify that cellular loss cannot fall back to Wi-Fi. Then prove a controlled transfer over BLE data with BLE control still authenticated; successful Wi-Fi forwarding does not prove BLE forwarding.

Repeat both R10 cases three times, keeping both apps awake in the foreground. For the phone-only drop, use an authorized local debug fault that closes the current BLE data endpoint without touching control; if that fault cannot be isolated, mark the case not run. Measure from local data close to the other end leaving the old path. **Trial threshold: at most 45 s in every run** (40 s watchdog budget + 5 s observation margin), without user reconnect or an unintended transport. Keep a numbered synthetic stream open for the phone-only drop; on automatic rebind verify byte order and no omissions or duplicates, and report stream failure separately. Record only sanitized elapsed times, mode/status transitions and outcomes.

If both cases retire within the bound, leave the protocol unchanged and record the observed delay. If either misses, investigate the data watchdog first; a settings-only timeout cannot solve phone-only loss. Revisit a mutually supported, generation-scoped close only if needed. Do not use session goodbye for data retirement: it ends resumable streams.
