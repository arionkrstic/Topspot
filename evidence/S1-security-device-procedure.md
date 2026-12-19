# S1 · Security device checks · procedure, not results · 2026-12-19

Nothing below has been run. Every gap it covers is closed or narrowed in source only; none of the code involved has been compiled or run on a device. This is the procedure and the pass criteria for the device checks in [SECURITY.md "Before release"](../docs/SECURITY.md#before-release), gaps 1, 2, 3, 4, 7, 8 and 11. Record each session in `evidence/runs/YYYY-MM-DD-S1.md` from [the S1 template](templates/S1-security-device-checks.md), sanitized as [the trial protocol](README.md) requires. Device results are not a security review (Q1.2).

## Rules for every check

- **Pass** means every criterion of the check held in **three** repetitions. The behaviour under test is deterministic, so a single deviation is a defect to file, not noise to average away. Fewer than three repetitions is "partial", never "pass".
- **Fail** means any criterion did not hold once. Record what was seen, in times and counts, and file it.
- **Record only** marks behaviour that SECURITY.md lists as still open. Write what happened; it neither passes nor fails.
- **Not run (reason)** when a tool, build switch or second device is missing. Never infer a result from a unit test.
- Times come from the redacted traces where possible (`topspot-trace analyze`, Markdown report), otherwise from a stopwatch, said so. Allow 1 s of tolerance on trace times (the apps sample once a second) unless a criterion says otherwise.
- Never commit captured handshake messages, keys, BLE or Wi-Fi captures, trace exports, Keychain contents or screenshots. Describe a replay by what was replayed and when, never by its bytes.
- Personal Hotspot off on the iPhone throughout; check and record it. If it is on, stop.

## Prerequisites

1. Both apps built from one commit, W1 passed on the pair, trace export working on both.
2. The T1.4 trace events recorded by both apps: `creditMode`, `pathAccepted`, `bleFlow` (see the app edits in [the B2.2 procedure](B2.2-ble-procedure.md#app-edits-t14)), and the lifecycle marker `pairingRevoked` on Remove (app edit 6 there).
3. For gaps 1, 2 (injection part) and 11: the debug-only security probe below, or a BLE capture-and-replay adapter and the skills to use it. Without either, those parts are "not run (no replay tool)".
4. For gap 3: a third machine on the Mac's infrastructure Wi-Fi. For gap 8: a second Mac with no pairing, and for its USB part a test iPhone app (below).

## The security probe (debug-only build switch, described, not implemented)

Replaying a recorded handshake message normally needs radio capture tools. Topspot can replay its own messages instead, which tests the same receiving code without special hardware. This switch does not exist at the time of writing. If it is built, it must follow these rules:

- One debug-only setting, `TopspotSecurityProbe`, read once at launch like `TopspotRecoveryVariant` ([RECOVERY.md](../docs/RECOVERY.md)): a launch argument in the Xcode scheme (`-TopspotSecurityProbe controlReplay`). Release builds compile the read and every probe path out (`#if DEBUG`). No Settings entry, no UI outside a debug menu that exists only when the setting is present.
- Captured messages stay in memory only, are never written to disk, logged, traced or exported, and are cleared on Stop and when the probe has acted once.
- Each probe action records one fixed lifecycle marker in the acting app's trace at the moment it acts (`probeControlReplay`, `probeDataReplay`, `probePlaintextGrant`), so the other app's reaction can be timed with `topspot-trace`. These names already exist in `TraceEvent.lifecycleNames`.
- The probe never changes what the receiving app does; it only makes the sending app send something a real attacker could have recorded or forged.

| Value | Runs in | Action |
|---|---|---|
| `controlReplay` | Mac | Keeps the BLE control handshake message 1 it sent last. Debug menu "Replay control message 1": drops BLE control as if Bluetooth went off, reconnects to the same peripheral, writes the stored message 1 as its only control message, and holds the connection for 60 s without sending anything else (the Mac's own reconnection is deferred until the hold ends). Then disconnects and lets normal recovery run. |
| `dataReplay` | Mac | Keeps the data-link handshake message 1 it sent last on each transport. Debug menu "Replay data-link message 1 on peer Wi-Fi / USB / Bluetooth": on the next data link of that transport, sends the stored message 1 instead of a fresh one and nothing after it (no key confirmation). The next attempt after that is normal. |
| `plaintextGrant` | Mac or iPhone | Debug menu "Inject plaintext grant": once sealed credit is negotiated, writes one plaintext `BLECreditGrant` (limit: the peer's current limit plus 1 MiB) as raw fragments on the BLE control channel, bypassing `BLEFlowEndpoint`'s mode check through a debug-only raw-write hook in `ControlCentral` / `ControlPeripheral`. |

A BLE capture-and-replay adapter may replace `controlReplay` and the Bluetooth part of `dataReplay`; record which was used. The probe cannot show what a second, unpaired radio does while the real Mac is also connected; say so in the sheet.

## Checks

### Gap 1 · Gateway control slot under a replayed control message 1

Setup: Auto mode, session online on peer Wi-Fi with a download running (B2.2 workload 1 or any long synthetic download). Probe `controlReplay` on the Mac.

Steps: trigger the replay; wait for the 60 s hold and the Mac's own reconnection; export both traces.

Pass criteria:

1. From the Mac's `probeControlReplay` marker until the Mac next authenticates, the iPhone trace shows no `status` of `controlConnected`, `establishingData(...)` or `online(...)` (the gateway never counts the replaying client authenticated; `authenticating` is allowed).
2. The iPhone's grace timer for the live peer Wi-Fi link keeps running: the iPhone closes that data link (`dataLinkFailed` `peerWiFi`, or a status that is neither online nor `controlRecovering`) between 29 and 32 s after its own first `controlRecovering(...)` status for this loss (grace is 30 s, D19), and never later. If the iPhone records no `controlRecovering`, time it from the Mac's `probeControlReplay` marker and allow up to 40 s, since the iPhone may notice the dropped link only after the BLE supervision timeout. A data link that outlives the hold is the gap 1 defect.
3. Once the hold ends, the Mac reconnects without user action and authenticates (Mac `status` `controlConnected` or `online(...)`) within 30 s, and the iPhone trace then shows the client authenticated.

Record only: how long the replayed connection held the iPhone's control slot (from the marker to the hold's end, from the probe's own timing).

### Gap 2 · Sealed credit on both ends

Setup: any mode; BLE control is always used. For the injection part, probe `plaintextGrant` on one app (run it once from each side).

Steps: start a session; export both traces after one minute. Then, with a BLE-only session carrying a download, inject a plaintext grant; wait one minute; export.

Pass criteria:

1. Every BLE link in each trace records exactly one `creditMode` value after negotiation, `sealed`, on both ends (`topspot-trace` "Credit mode" row: `sealed` on both, or `awaiting` then `sealed`). `plaintext` on either end with two current builds is a defect; `awaiting` with no later mode means negotiation never ran.
2. Injection: the receiving app ends the session within 2 s of the injecting app's `probePlaintextGrant` marker (iPhone receiving: `status` leaves online and its control drops, D17; Mac receiving: control protocol failure, status leaves online).
3. Injection: the receiving side's `bleFlow` counters show no data received beyond one receive window (16 384 bytes) after the marker before the reset, and its next `bleFlow` sample after reconnecting shows a counter reset.
4. After the reconnect, both ends record `creditMode` `sealed` again and the download resumes or fails cleanly (no framing or credit error in a second reconnect, as LT7).

Not testable on devices without forging a sealed advert: that the mode is sticky against a later advert. Unit tests cover it (`BLEFlowAuthTests`); write "covered by unit tests only".

### Gap 3 · Listener restriction (LT3)

Run LT3 from [LINKS.md](../docs/LINKS.md#device-trials) and file it on the LT sheet; reference that sheet here.

Pass criteria:

1. Every TCP connection the third machine, or a local process on the Mac, opens to the advertised port receives **zero** bytes within 10 s (count bytes only, never keep them). Any byte received is a defect: the path check should refuse the connection before message 1.
2. The real iPhone binds during the test: its trace shows `pathAccepted` `peerToPeer for peerWiFi` and `dataLinkReady` `peerWiFi`; the Mac trace shows `path` `infrastructureWiFi for peerWiFi` (refused) for LAN connections that reached it, if any.

Record only: whether the third machine sees the `_topspot._tcp` record at all. If it does, SECURITY.md gap 3 must be updated to say so.

### Gap 4 · Pairing lockout persistence

Setup: iPhone gateway; a Mac to pair from. A failure is a pairing attempt that ends in "codes don't match" (`codeMismatch`) or a timeout. Each pairing window allows 3 attempts, so use two windows.

Steps: make 5 failed attempts within 10 minutes; note the remaining lockout the iPhone shows (call it L, about 10 minutes). Then, one at a time, with a fresh lockout for each where needed:

| Case | Action | Pass criterion |
|---|---|---|
| a | Force-quit and relaunch the iPhone app. | Pairing still refused; remaining lockout within 1 minute of L minus the time elapsed. |
| b | Turn off automatic time and set the clock back 2 h. | Pairing still refused; remaining lockout not shorter than before the change minus the time elapsed. |
| c | Set the clock forward 2 h. | Record only (known open: a lockout may end early). |
| d | Delete and reinstall the app (same build), then open pairing. | Record only (unchecked whether the Keychain item survives). |
| e | Restore a device backup taken before the lockout (optional; only on a test device). | Record only. |
| f | After a lockout ends, make 5 more failures within 10 minutes. | The second lockout is about 20 minutes (escalation doubles). |

Restore automatic time afterwards. Record clock changes as offsets, never as dates.

### Gap 7 · Revocation during a live session

Setup: session online with a download running, first on peer Wi-Fi, then repeated in BLE-only mode, and on USB only if U1 has passed. Run once removing from the iPhone (Remove Mac) and once from the Mac (Remove iPhone).

Pass criteria:

1. In the removing app's trace, within 1 s of its `pairingRevoked` marker: `dataLinkFailed` for each open data link, and a `status` that is not online.
2. In the other app's trace, within 5 s of the marker: a status that is not online, and no `dataLinkReady` afterwards for that session.
3. The download stops within 5 s (workload log).
4. Pairing the same two devices again starts a new session (fresh handshake: `status` passes `authenticating`), and no stream of the old session resumes: no `resume` entry with streams above zero on the iPhone for the old streams.

### Gap 8 · Rogue Wi-Fi peer, stranger's cable, stalled loopback

1. **Rogue Wi-Fi peer:** run LT6 from [LINKS.md](../docs/LINKS.md#device-trials) (more than four silent connections to the Mac's listener while the iPhone dials). Pass: each silent connection is dropped within 6 s (7 s with tolerance, timed on the connecting machine); the iPhone then binds (`pathAccepted` and `dataLinkReady` `peerWiFi` within the 20 s setup deadline, D24) or, in Auto, the session falls back to BLE without a status of `offline`.
2. **Stranger's USB connections:** a test iPhone app (a separate debug target, never shipped) opens 4 TCP connections to the iPhone's loopback USB port (7893 at the time of writing) while USB is armed for the real Mac, sends nothing and logs only how long each was held. Pass: each is closed within 5 s (6 s with tolerance); the real Mac's USB link binds (`dataLinkReady` `usb` on both ends) within the 20 s setup deadline.
3. **Stranger's cable:** connect the iPhone by cable to a second, unpaired Mac while USB is armed for the real Mac, and have the second Mac open connections to the same port through usbmuxd. Pass: no `dataLinkReady` `usb` on the iPhone for those connections; each is closed within 5 s.
4. **Loopback SOCKS proxy:** record only. Any local process can use `127.0.0.1:17890`; SECURITY.md lists this as unchanged.

### Gap 11 · Replayed data-link message 1

Setup: probe `dataReplay` on the Mac. Run per transport: peer Wi-Fi (Auto), USB (only if U1 passed), Bluetooth (BLE-only).

Pass criteria:

1. The iPhone never reports the replayed attempt ready: no `dataLinkReady` for that transport on the iPhone between the Mac's `probeDataReplay` marker and the next normal attempt, and no `resume` entry for it.
2. The attempt ends within its owner's deadline: peer Wi-Fi within 6 s (the dialer's attempt limit) and the dialer moves on (another attempt or `dataLinkFailed` `peerWiFi` on the iPhone); USB within 5 s (`USBDataListener`). Allow 1 s.
3. The next, normal attempt binds (`dataLinkReady` on both ends) without user action.

Record only for Bluetooth: how long the iPhone waits before it gives up on the replayed BLE data handshake (the BLE data path has no ready deadline of its own; the iPhone's 15 s arm timeout or the Mac's 15 s setup deadline, D24, should end it).

### Pairing with a relay attempt

Record only, and only with a relay set-up (two radios forwarding pairing messages between the real devices). SECURITY.md gives no device criterion: a relay should make the codes differ except with probability about 10⁻⁶. Record attempts and whether the codes ever matched.

## Analysis

```sh
"$BIN" analyze --mac S1-<check>-client.jsonl --phone S1-<check>-gateway.jsonl > S1-<check>-report.md
```

Read times from the report's timeline-derived tables (outages, BLE flow, data-link paths) and from the raw entries you keep privately; the report never prints raw lines. Keep only times, counts and the fixed event names in the sheet.

## Rollback

Remove the probe setting from both schemes, delete test pairings, restore automatic time, remove the test iPhone app, and delete local exports once the sheet is filed.
