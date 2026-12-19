# W1 · First device demonstration · procedure, not results · 2026-12-19

Nothing below has been run. It is the exact procedure for the first Topspot demonstration on the test pair (iPhone 17 Pro Max, M2 MacBook Air). Record results in `evidence/runs/YYYY-MM-DD-W1.md` from [the W1 template](templates/W1-first-demo.md), sanitized as [the trial protocol](README.md) requires.

## Build

1. On the Mac: `xcodebuild -version`, `swift --version`, `xcodegen --version` (record all three).
2. `swift test --package-path Packages/TopspotCore` (expect the Linux CI count or more; record failures).
3. `swift build --package-path Packages/TopspotCore` compiles `TopspotBluetooth` and `TopspotNetwork`; fix and log any errors before continuing.
4. Copy `Config/TopspotSigning.xcconfig.example` to `Config/TopspotSigning.xcconfig`, set `TOPSPOT_ID` and a Personal Team `DEVELOPMENT_TEAM`. Never commit it.
5. `xcodegen generate --spec Topspot.yml`, then build `TopspotMac` and `TopspotPhone` (record exact errors, including entitlement or provisioning failures, per L1.2).

## Preconditions

- Personal Hotspot off on the iPhone; confirm in Settings and record it.
- USB cable disconnected.
- Mac Wi-Fi on but not joined to any network the iPhone is on (ideally no shared access point at all). iPhone Wi-Fi on, cellular data on.
- Bluetooth on both. Topspot granted Bluetooth and Local Network permission on both.

## Steps and pass criteria

| # | Action | Pass |
|---|---|---|
| 1 | iPhone: Start, then Pair a Mac. Mac: Pair an iPhone…, then Codes match on both. | Same six-digit code on both screens. Confirm on both. Both list the other as paired. |
| 2 | Mac: Connect with mode Auto. | Menu passes Looking → Verifying → Bluetooth connected (No Internet yet) → Connecting → Connected using peer-to-peer Wi-Fi. |
| 3 | Mac: `curl --socks5-hostname 127.0.0.1:17890 -o /tmp/obj https://<controlled endpoint>/<known object>` | Download completes; SHA-256 matches the known digest. |
| 4 | Check path. | The iPhone's data link was accepted only after `PathClassifier` saw `awdl`/`llw`: the iPhone's Share diagnostics trace shows `dataLinkReady` for `peerWiFi` and no `pathObserved` refusal before it ([LINKS.md](../docs/LINKS.md)). The trace does not name the accepted interface, so add a temporary debug log line for it. Record the interface name, never addresses. |
| 5 | Check egress. | The controlled endpoint logs a source address in the carrier's range, not the Mac's or a home network's. Do not commit the address. |
| 6 | iPhone: turn cellular data off mid-download. | Transfer stops; it does not continue over Wi-Fi. Status reports no cellular. |
| 7 | Mac: Disconnect. | Menu reads Not connected; `127.0.0.1:17890` refuses connections; Mac network settings unchanged (`scutil --nwi`, `netstat -rn` before and after). |
| 8 | Negative: unpaired Mac or revoked pairing. | No data path; iPhone shows no client; Mac reports Pairing required. |
| 9 | Negative: Bluetooth off on the Mac before Connect. | No connection over Wi-Fi or USB is attempted; Mac reports Bluetooth is off. |

## Known gaps before this run

- Neither app has been compiled. Expect fixes.
- USB is wired on the Mac in source (`USBLink`, [USB.md](../docs/USB.md)) but untested; whether the sandboxed Mac app may reach usbmuxd is unknown. This run uses no cable; USB has its own trials.
- Open streams are meant to resume across a change of link (D11), but that is wired in source only and unproven; record whether a stream survives, do not assume it.
- Data links use wire version 2 (`topspot-data-v2`, D20): both apps must be built from the same commit.
- Locked-screen behavior is out of scope here (W2).
