# W1 · First device demonstration · result sheet

> Template, not a result. Copy to `evidence/runs/YYYY-MM-DD-W1.md`, fill in every field and delete these quoted lines. Procedure: [W1 first demonstration](../W1-first-demo-procedure.md). Write only what you observed; use `not run (reason)` or `unknown` where you have no value. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.

## Run

| Field | Value |
|---|---|
| Identifier | `W1` |
| Date (UTC) | |
| Operator | role only, e.g. maintainer |
| Build commit (both apps) | |
| Both apps built from that commit | yes / no (no makes the run invalid: data links need the same wire version) |
| Data-link wire label at that commit (`SecureDataLink.label`) | |
| Control codec version at that commit (`ControlCodec.version`) | |
| Build variant and signing | Debug / Release; Personal Team / paid team / unsigned (no team ID) |
| Mac | model family and chip, macOS version and build (no serial, no name) |
| iPhone | model, iOS version and build (no serial, no name, no phone number) |
| Xcode, Swift, XcodeGen versions | from Build step 1 |
| Cellular conditions | technology and bars as the phone shows them (no carrier account details) |
| Battery and charging | Mac: % and charging or not; iPhone: % and charging or not |
| Low Power Mode | Mac on/off; iPhone on/off |

## Build (procedure section "Build")

| Step | Command or action | Result |
|---|---|---|
| 1 | `xcodebuild -version`, `swift --version`, `xcodegen --version` | |
| 2 | `swift test --package-path Packages/TopspotCore` | tests executed: … failures: … (expect the Linux CI count or more) |
| 3 | `swift build --package-path Packages/TopspotCore` | ok / errors (paste redacted errors below) |
| 4 | Signing file copied and set, not committed | yes / no |
| 5 | `xcodegen generate --spec Topspot.yml`, build `TopspotMac` and `TopspotPhone` | ok / errors (entitlement or provisioning failures per L1.2) |

Redacted build errors (replace paths with `<repo>/…`, remove team and bundle IDs):

```text

```

## Preconditions (procedure section "Preconditions")

| Check | Observed |
|---|---|
| Personal Hotspot off on the iPhone, checked in Settings | yes / no (no: stop, the run is invalid) |
| USB cable disconnected | |
| Mac Wi-Fi on and not joined to any network the iPhone is on; shared access point present? | joined: none / other network (no name); shared AP: yes / no |
| iPhone Wi-Fi on, cellular data on | |
| Bluetooth on both | |
| Bluetooth and Local Network permission granted to Topspot on both | |

## Steps (procedure section "Steps and pass criteria")

Pass criteria are copied from the procedure as of 2026-12-19. If the procedure has changed, use its current text and say so here.

| # | Action | Pass criterion (copied) | Observed | Pass / fail / not run |
|---|---|---|---|---|
| 1 | iPhone: Start, then Pair a Mac. Mac: Pair an iPhone…, then Codes match on both. | Same six-digit code on both screens. Confirm on both. Both list the other as paired. | (do not write the code) | |
| 2 | Mac: Connect with mode Auto. | Menu passes Looking → Verifying → Bluetooth connected (No Internet yet) → Connecting → Connected using peer-to-peer Wi-Fi. | states seen, in order: | |
| 3 | Mac: run the procedure’s controlled HTTPS probe. | Probe exits 0 with HTTP 200 and an independently known object digest match. | size, time, digest match yes/no (no host, no URL) | |
| 4 | Check path. | For this transfer the iPhone trace shows `pathAccepted` with `peerToPeer for peerWiFi` before `dataLinkReady` for `peerWiFi`, with no intervening link loss or path refusal. Corroborate the active connection’s peer route independently: an available interface alone does not pass. | ordered positive events: yes/no/unknown; independent evidence of the active peer route: method and result, or unknown (no raw logs or addresses) | |
| 5 | Check egress. | The controlled endpoint logs a source address in the carrier's range, not the Mac's or a home network's. Do not commit the address. | in carrier range: yes / no / unknown (no address) | |
| 6 | While a separate long-lived controlled transfer is receiving bytes, turn cellular data off. | Active transfer stops; fresh probe fails; status reports no cellular. If transfer ended before toggle, the result is inconclusive. | | |
| 7 | Mac: Disconnect. | Menu reads Not connected; `127.0.0.1:17890` refuses connections; Mac network settings unchanged (`scutil --nwi`, `netstat -rn` before and after). | same controlled probe now fails: yes / no; before/after outputs identical: yes / no; if no, which kind of entry changed (no addresses) | |
| 8 | Negative: unpaired Mac or revoked pairing. | No data path; iPhone shows no client; Mac reports Pairing required. | which case was run: | |
| 9 | Negative: Bluetooth off on the Mac before Connect. | No connection over Wi-Fi or USB is attempted; Mac reports Bluetooth is off. | | |

Known gaps from the procedure to observe, not assume:

| Question | Observed |
|---|---|
| Did an open stream survive a change of link (D11)? | yes / no / not exercised |
| Anything that fell back to BLE data or USB without being chosen | |

## Verdict

| Field | Value |
|---|---|
| Verdict | pass (all 9 steps pass) / fail (list steps) / incomplete (list steps not run and why) |
| Blocker | |
| Next experiment | |
| Rollback | e.g. revoke the pairing on both devices and restore the original cellular setting |

## Attached files

Commit only redacted, reviewed text. Never commit trace exports (`.jsonl`), packet captures, screenshots or raw command output.

| File | What it is | Reviewed and redacted |
|---|---|---|
| (none, or `evidence/runs/YYYY-MM-DD-W1-…`) | | |

Kept private, outside the repository (name only, never the path): Mac and iPhone trace exports, line counts: Mac …, iPhone ….

## Redaction checklist

- [ ] No device names, serial numbers, UDIDs, Bluetooth identifiers or MAC addresses.
- [ ] No IP addresses (carrier, LAN, link-local), host names, URLs or the controlled endpoint's name.
- [ ] No network names (SSID), carrier account details or phone number.
- [ ] No team ID, real bundle ID, Apple ID or provisioning profile name.
- [ ] No personal paths (home directory → `<home>`, repository path → `<repo>`).
- [ ] No pairing code, keys, Keychain content or browsing history.
- [ ] `scutil --nwi` and `netstat -rn` outputs summarised as same / different, not pasted.
- [ ] Screen run on this file (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

Append to `agents/WORKLOG.md` (real values, each field on its own line), with a matching README Progress line:

```markdown
## YYYY-MM-DD · W1 · <owner> · <branch> · active
- Work: Ran the W1 first device demonstration at <commit> on <Mac model> and <iPhone model>; filed evidence/runs/YYYY-MM-DD-W1.md.
- Evidence: Steps passed <list>, failed <list>, not run <list with reason>; path <interface name>; egress in carrier range <yes/no/unknown>; build and test counts <…>.
- Blockers: <none, or the failing step and what is unknown>.
- Next: <exact next command or experiment>; rollback <…>.
```

```markdown
- YYYY-MM-DD · W1 — <One factual sentence: what ran on devices, what passed and what failed>.
```
