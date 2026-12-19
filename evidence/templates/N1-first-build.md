# N1 · First build on a Mac · result sheet

> Template, not a result. Copy to `evidence/runs/YYYY-MM-DD-N1-first-build.md`. Procedure: [APPSTORE.md "First build on a Mac · checklist"](../../docs/APPSTORE.md#first-build-on-a-mac--checklist); the W1 procedure's "Build" section covers the same ground and its results can go in the W1 sheet instead. Write only what you observed; use `not run (reason)` or `unknown` where you have no value. Delete these quoted lines. Follow [How to file evidence](../README.md#how-to-file-evidence) before committing.

## Run

| Field | Value |
|---|---|
| Identifier | `N1-first-build` |
| Date (UTC) | |
| Operator | role only |
| Build commit | |
| Data-link wire label (`SecureDataLink.label`) and `ControlCodec.version` at that commit | |
| Mac used to build | model family and chip, macOS version and build |
| Xcode (`xcodebuild -version`), Swift (`swift --version`), XcodeGen (`xcodegen --version`) | |
| Signing | none (`CODE_SIGNING_ALLOWED=NO`) / Personal Team / paid team (no team ID) |
| Devices for steps 7–10 | Mac: model, macOS; iPhone: model, iOS (no serials or names) |

## Checklist

The expected result is copied from APPSTORE.md as of 2026-12-19. Where the checklist states none, the row says so; record what you saw.

| # | Step (shortened) | Expected (copied) | Observed | Result |
|---|---|---|---|---|
| 1 | Install XcodeGen and a current Xcode with iOS and macOS SDKs. | None stated. | versions above | done / not done |
| 2 | Copy `Config/TopspotSigning.xcconfig.example`, set `TOPSPOT_ID` and `DEVELOPMENT_TEAM`. | Never commit it. | file untracked and not staged: yes / no | |
| 3 | `xcodegen generate --spec Topspot.yml` | None stated. | ok / error (redacted below) | |
| 4 | `git status --short Topspot/`, `git diff Topspot/`; `plutil -lint …` | The regenerated Info.plist and entitlements files must have the same keys and values as the committed copies (formatting-only differences are acceptable; any key difference is a bug to fix in `Topspot.yml`). | key differences (key names only): … ; `plutil` result: … | |
| 5 | Compile without signing: `TopspotMac` (`CODE_SIGNING_ALLOWED=NO`) and `TopspotPhone` (iOS Simulator). | None stated ("Expect Swift fixes"). | Mac: ok / n errors; Phone: ok / n errors | |
| 6 | Check the products. | `Topspot.app/PlugIns/TopspotWidgets.appex` exists in the iPhone app; `PrivacyInfo.xcprivacy` is in each target's Copy Bundle Resources, once; the Mac app has `LSUIElement` and no Dock icon. | appex: … ; privacy manifest per target: … ; `LSUIElement` and no Dock icon: … | |
| 7 | Signed builds on devices with automatic signing; `codesign -d --entitlements - <path to Topspot.app>`. | Confirm the Mac's profile carries `keychain-access-groups`, and note whether a free Personal Team accepts it. | `keychain-access-groups` present: … ; Personal Team accepted: yes / no / not tried | |
| 8a | Deny Bluetooth. | No mode starts, clear message. | message wording: … | |
| 8b | Deny Local Network. | Peer Wi-Fi unavailable, BLE still works. | | |
| 8c | Turn off cellular data for Topspot. | Sharing fails, no Wi-Fi fallback. | | |
| 8d | Disable Live Activities. | No functional change. | | |
| 8e | Permission prompts. | Each permission prompt appears with the strings above (APPSTORE.md "Permissions"). | prompts seen: … | |
| 8f | Pair, confirm, Start, pass traffic in the foreground. | None stated beyond doing it; W1 is the full check. | | |
| 9 | Sandbox and usbmuxd: one iPhone on the cable, USB only. | None stated: record what `USBLink` reports (see APPSTORE.md "Open decision"). | `.unavailable` / `sandboxDenied` / connected: … (or see the U1 sheet trial 8) | recorded / not run |
| 10 | Background the iPhone app and observe BLE control with the W2 trace tools. | None stated: "Record, do not tune; nothing here may add another background mode." | | recorded / not run |
| 11 | Archive the iPhone app; Xcode Organizer › Generate Privacy Report. | Confirm it lists only the three categories above and no collected data. Upload validation will also report the missing icons. | categories listed: … ; collected data: … ; icon warning: … | |

Redacted compiler and signing errors (file and line relative to `<repo>`, no team ID, bundle ID or profile name; first occurrence of each distinct error is enough, with a count):

```text

```

## Verdict

| Field | Value |
|---|---|
| Verdict | built and checked / built with failures (list) / did not build (first blocking error) |
| Source fixes needed (file and one line each; fixes go in a separate logged commit) | |
| Blocker | |
| Next experiment | usually the W1 procedure |
| Rollback | delete the generated `Topspot.xcodeproj` and `Config/TopspotSigning.xcconfig` if abandoning; revert regenerated plists if keys changed |

## Attached files

| File | What it is | Reviewed |
|---|---|---|
| (none) | | |

Never commit `Config/TopspotSigning.xcconfig`, the generated project, build logs, `codesign` output, provisioning profiles, the privacy report PDF or screenshots. Paste only the redacted lines above.

## Redaction checklist

- [ ] No team ID, real bundle ID, Apple ID, certificate or provisioning profile name (`codesign` and Xcode errors carry them: replace with `<team>`, `<bundle-id>`).
- [ ] No personal paths: DerivedData and home paths replaced with `<derived>` and `<home>`, repository path with `<repo>`.
- [ ] No device names, serials, UDIDs or ECIDs (Xcode's device list and signing errors carry them).
- [ ] Screen run on this file (see [How to file evidence](../README.md#how-to-file-evidence)) and every hit checked.

## Engineering record

```markdown
## YYYY-MM-DD · N1 · <owner> · <branch> · active
- Work: Ran the first-build checklist (docs/APPSTORE.md) at <commit> with Xcode <version>; filed evidence/runs/YYYY-MM-DD-N1-first-build.md.
- Evidence: xcodegen <ok/error>; plist key differences <none/list>; TopspotMac <ok/n errors>; TopspotPhone <ok/n errors>; steps 7–11 <results or not run with reason>.
- Blockers: <none, or the first blocking error>.
- Next: <exact next command>; rollback <…>.
```

```markdown
- YYYY-MM-DD · N1 — <One factual sentence: whether both apps built on an Apple SDK and what failed>.
```
