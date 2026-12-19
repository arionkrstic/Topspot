# U1 · USB trials · result sheet

> Template, not a result. One sheet per test session; mark trials you did not run `not run (reason)`. Copy to `evidence/runs/YYYY-MM-DD-U1.md`. Procedure: [USB.md "Trials still owed"](../../docs/USB.md#trials-still-owed-readme-u11), with the sandbox decision in [APPSTORE.md](../../docs/APPSTORE.md#open-decision--sandbox-and-usbmuxd-u11) and the rules in [the trial protocol](../README.md). Write only what you observed. Delete these quoted lines. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.

## Run

| Field | Value |
|---|---|
| Identifier | `U1` (trials run: …) |
| Date (UTC) | |
| Operator | role only |
| Build commit (both apps) and whether both apps came from it | |
| Data-link wire label (`SecureDataLink.label`) and `ControlCodec.version` at that commit | |
| Build variant, signing and sandbox | Debug / Release; sandboxed yes / no; local uncommitted entitlement change (APPSTORE option A) yes / no |
| Mac | model family and chip, macOS version and build |
| iPhone(s) | model, iOS version and build; second iPhone for trial 3: model and iOS only |
| Cable | kind only (USB-C to USB-C, USB-C to Lightning; direct or through a hub) |
| Personal Hotspot checked off throughout | yes (no: stop) |
| "Trust This Computer?" state before the session | already trusted / not yet asked / denied |

## Trials

Expected results are copied from USB.md as of 2026-12-19. Where USB.md states none, the row says so; record what you saw.

| # | Trial (copied) | Expected (copied) | Observed | Result |
|---|---|---|---|---|
| 1 | Charging only: cable attached in Auto for 10 minutes. | Trace shows no USB proposal. | `proposal` entries with `usb` in the Mac trace: … | pass / fail / not run |
| 2 | USB only with one iPhone. | Handshake completes, `curl` through 127.0.0.1:17890 works, trace shows `usb` active. | handshake: … ; curl size and digest match: … ; trace `dataLinkReady` `usb`: … | |
| 3 | Two iPhones attached. | Open refuses with the "more than one iPhone" reason; nothing connects. | reason shown (wording, no device names): … | |
| 4 | Trust denied on the iPhone. | None stated: "record what usbmuxd reports and what the user sees". | usbmuxd result: … ; Mac note shown: … ; iPhone shows: … | recorded / not run |
| 5 | Mid-transfer detach under USB only. | Offline `cableDetached`, no fallback; replug within 120 s resumes a byte-exact transfer. | status after detach: … ; any data on peer Wi-Fi or BLE: … ; replug after … s; digest match: … | |
| 6 | Return to Auto by explicit choice after detach. | None stated beyond the trial title; USB.md "Detach" says detach never switches the mode. | mode stayed USB only until chosen: … ; after choosing Auto, link: … | recorded / not run |
| 7 | Reconnect storm: plug and unplug ten times in a minute. | No crash, no leaked connections, no USB in Auto. | crashes: … ; open connections after (count, how measured): … ; USB proposals while in Auto: … | |
| 8 | Sandbox: whether a sandboxed `TopspotMac` can reach `/var/run/usbmuxd`. | None stated: record the result. APPSTORE.md: record whether `USBLink` reports `.unavailable` / `sandboxDenied`, then repeat with option A in a local, uncommitted entitlements change. | sandboxed: attachment … , open … ; option A: attachment … , open … | recorded / not run |

Known race to watch (USB.md "Detach"): socket closes before usbmuxd's detach event, one USB retry and `dataPathFailed`, then no cable.

| Seen | Data moved to another link |
|---|---|
| yes / no / not observable | yes / no |

## Verdict

| Field | Value |
|---|---|
| Trials passed / failed / recorded only / not run | |
| Sandbox finding for the maintainer's option A / B / C decision (finding only, not the decision) | |
| Blocker | |
| Next experiment | |
| Rollback | revert the local entitlements change; detach the cable; set the mode back to Auto by choice |

## Attached files

| File | What it is | Reviewed |
|---|---|---|
| (none, or a reviewed `topspot-trace` report) | | |

Never commit trace exports, usbmuxd logs, `ioreg`/System Information output, the entitlements change, screenshots or raw Console output.

## Redaction checklist

- [ ] No usbmuxd device IDs, UDIDs, serial numbers, ECIDs or device names (usbmuxd messages often carry them: paraphrase the result code instead).
- [ ] No team ID, real bundle ID or provisioning profile name in entitlement or `codesign` notes.
- [ ] No IP addresses, host names, URLs or the controlled endpoint's name.
- [ ] No personal paths (home directory → `<home>`); `/var/run/usbmuxd` may stay, it is a system path.
- [ ] Screen run on this file (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

```markdown
## YYYY-MM-DD · U1.1 · <owner> · <branch> · active
- Work: Ran USB trials <list> at <commit> on <Mac model> and <iPhone model>; filed evidence/runs/YYYY-MM-DD-U1.md.
- Evidence: Passed <list>; failed <list>; recorded <trust denial and sandbox findings>; not run <list with reason>.
- Blockers: <none, or sandbox denial, trust prompt, race seen>.
- Next: <exact next trial or the sandbox decision for the maintainer>; rollback <…>.
```

```markdown
- YYYY-MM-DD · U1 — <One factual sentence: which USB trials ran on devices and what they showed>.
```
