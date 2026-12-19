# S1 · Security device checks · result sheet

> Template, not a result. One sheet per test session; mark checks you did not run `not run (reason)`. Copy to `evidence/runs/YYYY-MM-DD-S1.md`. Source: [SECURITY.md "Known gaps"](../../docs/SECURITY.md#known-gaps) and ["Before release"](../../docs/SECURITY.md#before-release), gaps 1, 2, 3, 4, 7, 8 and 11. Write only what you observed. Delete these quoted lines. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.
>
> Procedure and pass criteria: [S1-security-device-procedure.md](../S1-security-device-procedure.md). A check passes only when every criterion there held in three repetitions; one deviation is a failure to file; "record only" rows neither pass nor fail. Each "Expected" cell below copies the behaviour the gap text says the source now has, and the "Pass criteria" cell names the procedure's criteria. Replays without radio tools use the debug-only `TopspotSecurityProbe` switch the procedure describes (not implemented at the time of writing); without it or a replay adapter, write "not run (no replay tool)". Device results here are not a security review (Q1.2).

## Run

| Field | Value |
|---|---|
| Identifier | `S1` (checks run: …) |
| Date (UTC) | |
| Operator | role only |
| Build commit (both apps) and whether both apps came from it | |
| Data-link wire label (`SecureDataLink.label`) and `ControlCodec.version` at that commit | |
| Build variant and signing | |
| Mac | model family and chip, macOS version and build |
| iPhone | model, iOS version and build |
| Test tools used (kind only, e.g. "BLE capture and replay adapter", "second Mac on the same Wi-Fi", "test iPhone app opening loopback port 7893") | |
| Probe or tools used per check (`TopspotSecurityProbe` value, replay adapter, test iPhone app, second Mac) | |
| Repetitions per check | |
| Personal Hotspot checked off throughout | yes (no: stop) |

## Checks

| Gap | Check (from "Before release") | Expected (copied from the gap text, 2026-12-19) | Pass criteria (procedure section) | How it was run | Observed | Pass / fail / partial / record only / not run |
|---|---|---|---|---|---|---|
| 1 | Test the gap 1 fix on devices; the gateway's control slot under a replayed message 1. | The gateway counts a client as authenticated only when its first sealed message opens. A replayed message 1 can still occupy the control slot until the Mac reconnects. (Before the fix a replay could make the gateway show the Mac as connected and cancel the grace timer for an existing data link.) | Gap 1, criteria 1–3: no `controlConnected`/`establishingData`/`online` on the iPhone until the Mac re-authenticates; data link closed 29–32 s after the iPhone's `controlRecovering`; Mac recovers within 30 s after the hold. | | Gateway showed the Mac as connected: … ; grace timer for a live data link kept running: … ; slot held until: … | |
| 2 | Check on devices that sealed credit is negotiated on both ends. | Each end grants nothing until the peer's sealed capability advert opens; if both advertise `ControlFeatures.sealedCredit`, grants are sealed and a plaintext grant on the radio fails the endpoint (`plaintextCreditRefused`); the choice is sticky. Traced from T1.4: `creditMode` on each end, shown in the `topspot-trace` report's "Credit mode" row. | Gap 2, criteria 1–4: `creditMode` `sealed` on both; injected plaintext grant ends the session within 2 s, no data beyond one window, `sealed` again after reconnect. | | Mac `creditMode`: … ; iPhone `creditMode`: … ; injected plaintext grant (if attempted): … | |
| 3 | Confirm the listener restriction with device trial LT3. | Unverified in source: the Bonjour record should appear only on `awdl*`/`llw*`. Until LT3, assume devices on the same Wi-Fi can see that a Topspot Mac is listening. | Gap 3: zero bytes to every LAN or local connection within 10 s; real iPhone binds (`pathAccepted` `peerToPeer for peerWiFi`); visibility record only. | See the LT sheet. | LT sheet: `evidence/runs/…` ; visible on the LAN: … | |
| 4 | Check that a lockout survives restarting the app, reinstalling it and changing the clock. | 5 failures in 10 minutes lock pairing for 10 minutes. Failures and lockouts persist across app restarts and new windows. If the clock reads earlier than the latest time recorded, the remaining lockout is kept, never less. Still open, so record only: a clock set forward ends a lockout early; whether the record survives reinstalling the app or restoring a backup is unchecked. | Gap 4, cases a, b, f pass/fail; c, d, e record only. | | after restart: … ; after clock set back: … ; after clock set forward: … ; after reinstall: … ; after backup restore (if run): … | |
| 7 | Revocation during a live session. | Both apps call `replaceAllowedKeys` with the remaining keys; if the session's peer is gone the session ends at once and the app drops control, the data links bound to it and the mux. Restoring the key does not revive the session. | Gap 7, criteria 1–4: remover closes links within 1 s of `pairingRevoked`; peer not online within 5 s; download stops within 5 s; re-pairing starts fresh, no old streams resume. | | revoked on: Mac / iPhone ; control ended: … ; data link closed: … ; streams ended: … ; re-adding the key revived it: … | |
| 8 | A rogue Wi-Fi peer and a stranger's cable; stalled loopback. | Mac peer Wi-Fi listener: at most 4 pending handshakes for at most 6 s each, first to complete binds. iPhone USB loopback listener: at most 4 pending handshakes for at most 5 s each, the first whose key confirmation opens binds; another app that connects first costs a slot for seconds. The loopback SOCKS proxy part is unchanged (any local process can use it). | Gap 8, parts 1–3: silent connections dropped within 6 s (Wi-Fi) / 5 s (USB), real link binds within 20 s or falls back to BLE; part 4 record only. | | longest stalled connection held (s): … ; real link bound: … | |
| 11 | Replayed data-link message 1. | The iPhone is ready only after the Mac's key confirmation opens as the first record; a replayed message 1 is answered with message 2 but the attempt fails or times out (10 s `SecureConnection`, 5 s USB listener, 6 s dialer attempt) and the dialer moves on. Still open: the BLE data path has no ready deadline of its own. | Gap 11, criteria 1–3: replayed attempt never ready; ends within 6 s (peer Wi-Fi) / 5 s (USB); next attempt binds; Bluetooth wait record only. | | link reported ready: … ; time to failure (s): … ; dialer moved on: … | |
| — | Pairing with a relay attempt (also in "Before release"). | No gap text states a device criterion. The pairing layer row says a relay matches the codes with probability about 10⁻⁶ per attempt. | Record only. | | | record only / not run |

## Verdict

| Field | Value |
|---|---|
| Checks passed / failed / partial / record only / not run | |
| Failures found (each is a defect report) | |
| Blocker | e.g. no BLE replay tool, no test app for loopback port 7893 |
| Next experiment | |
| Rollback | remove the `TopspotSecurityProbe` setting; revoke test pairings; restore automatic time; remove the test app |

## Attached files

| File | What it is | Reviewed |
|---|---|---|
| (none, or a reviewed `topspot-trace` report) | | |

Never commit recorded handshake messages, BLE or Wi-Fi captures, keys, Keychain dumps, trace exports or screenshots. Describe a replay by what was replayed and when, never by its bytes.

## Redaction checklist

- [ ] No handshake bytes, keys, session hashes, TXT tags or pairing codes.
- [ ] No Bluetooth peripheral identifiers, MAC addresses, device names, serials or UDIDs.
- [ ] No IP addresses, host names or network names.
- [ ] No Keychain item contents; item names from SECURITY.md (for example `pairing-ledger`) may stay.
- [ ] Clock changes recorded as offsets ("set back 2 h"), not as personal dates and times.
- [ ] No personal paths.
- [ ] Screen run on this file (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

```markdown
## YYYY-MM-DD · S1 · <owner> · <branch> · active
- Work: Ran security device checks for gaps <list> at <commit> on <Mac model> and <iPhone model>; filed evidence/runs/YYYY-MM-DD-S1.md.
- Evidence: Passed <gaps>; failed <gaps, with what was seen>; record only <gaps, with what was seen>; not run <gaps with reason>.
- Blockers: <none, or missing replay tool or test app>.
- Next: <exact next check or fix>; rollback <…>.
```

```markdown
- YYYY-MM-DD · S1 — <One factual sentence: which security gaps were checked on devices and what they showed>.
```
