# LT1–LT7 · Data and control link trials (W1.2) · result sheet

> Template, not a result. One sheet per test session; fill in the trials you ran and mark the rest `not run (reason)`. Copy to `evidence/runs/YYYY-MM-DD-LT.md` (or `YYYY-MM-DD-LT3.md` for a single trial). Procedure: [LINKS.md "Device trials"](../../docs/LINKS.md#device-trials), with the rules in [the trial protocol](../README.md). Write only what you observed. Delete these quoted lines. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.

## Run

| Field | Value |
|---|---|
| Identifier | `LT` (trials run: …) |
| Date (UTC) | |
| Operator | role only |
| Build commit (both apps) and whether both apps came from it | |
| Data-link wire label (`SecureDataLink.label`) and `ControlCodec.version` at that commit | |
| Build variant and signing | |
| Mac | model family and chip, macOS version and build |
| iPhone | model, iOS version and build |
| Extra devices (LT3, LT4, LT6) | kind only, e.g. "a second Mac", "a Linux laptop" (no names) |
| Personal Hotspot checked off throughout | yes (no: stop) |
| Temporary debug logging added for this session (what, and removed afterwards) | |

## Trials

Pass criteria are copied from LINKS.md as of 2026-12-19. If the page has changed, use its current text and say so.

### LT1 · Interface types and expensive flag

Setup (copied): Log `NWInterface.type` and `NWPath.isExpensive` for every interface the path monitor, the browser results and a ready peer connection report, on both devices.

Pass (copied): `awdl0`/`llw0` are not `.other` and not expensive; `utun*` is `.other`. Otherwise change `TopspotBonjour.prohibitedInterfaceTypes` and record why.

| Device | Source (monitor / browser result / ready connection) | Interface name (`awdl0`, `llw0`, `en0`, `utun3`…) | Type | Expensive |
|---|---|---|---|---|
| Mac | | | | |
| iPhone | | | | |

| Result | pass / fail / not run | Change to `prohibitedInterfaceTypes` needed, and why |
|---|---|---|
| | | |

### LT2 · Both on the same infrastructure Wi-Fi

Setup (copied): Mac and iPhone both joined to the same infrastructure Wi-Fi; start a peer Wi-Fi session.

Pass (copied): Link binds; trace shows `peerToPeer`; no `pathRejected` for `infrastructureWiFi`; traffic counters on `en0` do not grow with the transfer.

| Check | Observed |
|---|---|
| Link binds | |
| Trace path value | |
| Any `pathRejected` for `infrastructureWiFi` | |
| `en0` byte counters before / after the transfer, and transfer size (counts only) | |
| Result | pass / fail / not run |

### LT3 · Listener exposure on the LAN and to local processes

Setup (copied): Third machine on the Mac's Wi-Fi browses `_topspot._tcp` and opens TCP connections to the advertised port over the LAN; also from a local process on the Mac.

Pass (copied): Record whether the service is visible and connections are accepted. Required: no handshake byte is sent to them, the real iPhone still binds. If visible, update SECURITY gap 3.

| Check | From the LAN machine | From a local process on the Mac |
|---|---|---|
| Service visible in browse | | |
| TCP connection accepted | | |
| Bytes received from the Mac before closing (expect 0) | | |
| Real iPhone still binds | | |
| Result | pass / fail / not run | |
| SECURITY gap 3 needs an update | yes / no | |

### LT4 · Copied advertisements

Setup (copied): Second device copies the session's TXT tag: (a) new name, silent; (b) new name, closes at once; (c) same instance name; (d) eight copies.

Pass (copied): iPhone binds to the real Mac within 30 s in (a)–(c), with the failures counted; in (d) either binds or falls back to BLE cleanly.

| Case | Bound to real Mac | Time to bind (s) | Failed attempts counted | Fell back to BLE | Result |
|---|---|---|---|---|---|
| (a) new name, silent | | | | | |
| (b) new name, closes at once | | | | | |
| (c) same instance name | | | | | |
| (d) eight copies | | | | | |

### LT5 · VPN and tunnels

Setup (copied): VPN connected on the Mac, then on the iPhone, before and after the session starts; then with Topspot system routing on (R1).

Pass (copied): Link stays on AWDL or is refused; never carried by a utun; no peer traffic enters Topspot's utun.

| Case | Link interface or refused | Carried by a utun | Peer traffic in Topspot's utun | Result |
|---|---|---|---|---|
| VPN on Mac, before session | | | | |
| VPN on Mac, after session start | | | | |
| VPN on iPhone, before session | | | | |
| VPN on iPhone, after session start | | | | |
| Topspot system routing on (R1) | | | | not run until R1 exists |

Name VPN products by kind only (for example "IKEv2 profile", "WireGuard app"), never server or account.

### LT6 · Listener slot exhaustion

Setup (copied): Open more than four silent connections to the Mac's listener from the LAN or AWDL while the iPhone dials.

Pass (copied): Each is dropped within 6 s; the iPhone binds after retrying or the session falls back to BLE.

| Check | Observed |
|---|---|
| Number of silent connections and where from (LAN / AWDL) | |
| Longest time a silent connection was held (s) | |
| iPhone bound after retrying / fell back to BLE | |
| Result | pass / fail / not run |

### LT7 · Control loss events

Setup (copied): During a session: Remove Mac and Stop on the gateway; toggle Bluetooth on the Mac; walk out of range.

Pass (copied): One control loss per event in the Mac trace, a fresh handshake on reconnect, no framing or credit error after reconnecting.

| Event | Control losses in Mac trace | Fresh handshake on reconnect | Framing or credit error after reconnect | Result |
|---|---|---|---|---|
| Remove Mac on the gateway | | | | |
| Stop on the gateway | | | | |
| Bluetooth off and on, Mac | | | | |
| Out of range and back (distance, no location) | | | | |

## Verdict

| Field | Value |
|---|---|
| Trials passed / failed / not run | |
| Assumptions in LINKS.md confirmed or refuted (LT1 types, LT3 listener restriction) | |
| Blocker | |
| Next experiment | |
| Rollback | remove temporary debug logging; disconnect test VPNs; stop the extra devices |

## Attached files

| File | What it is | Reviewed |
|---|---|---|
| (none, or a reviewed `topspot-trace` report) | | |

Never commit trace exports, packet captures (LT3 and LT6 need none: record counts), screenshots or raw `ifconfig`/`netstat` output.

## Redaction checklist

- [ ] Interface names kept; every IP address, MAC address and Bonjour instance name removed.
- [ ] No network names (SSID), VPN servers, accounts or profile names.
- [ ] No device names, serials or Bluetooth identifiers, including for the extra devices.
- [ ] TXT tag values not copied into this sheet.
- [ ] No personal paths.
- [ ] Screen run on this file (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

```markdown
## YYYY-MM-DD · W1.2 · <owner> · <branch> · active
- Work: Ran link trials <LT list> at <commit> on <Mac model> and <iPhone model>; filed evidence/runs/YYYY-MM-DD-LT.md.
- Evidence: Passed <list>; failed <list with the criterion that failed>; not run <list with reason>; LT1 types <summary>; LT3 visibility <yes/no>.
- Blockers: <none, or what failed or remains unknown>.
- Next: <exact next trial or fix>; rollback <…>.
```

```markdown
- YYYY-MM-DD · W1.2 — <One factual sentence: which link trials ran on devices and what they showed>.
```
