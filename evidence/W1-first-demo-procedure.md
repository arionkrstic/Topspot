# W1 · First device demonstration · procedure, not results · 2026-12-19

Nothing below has been run. It is the exact procedure for the first Topspot demonstration on the test pair (iPhone 17 Pro Max, M2 MacBook Air). Record results in `evidence/runs/YYYY-MM-DD-W1.md` from [the W1 template](templates/W1-first-demo.md), sanitized as [the trial protocol](README.md) requires.

## Build

1. On the Mac: `xcodebuild -version`, `swift --version`, `xcodegen --version` (record all three).
2. `swift test --package-path Packages/TopspotCore` (expect the Linux CI count or more; record failures), then `swift build --package-path Packages/TopspotCore`, which compiles `TopspotBluetooth` and `TopspotNetwork` for the first time; fix and log any errors before continuing.
3. Signing, generation and both app builds as in [the first-build checklist](../docs/APPSTORE.md#first-build-on-a-mac--checklist) steps 2–7, with a Personal Team `DEVELOPMENT_TEAM`. Record exact errors, including entitlement or provisioning failures (L1.2).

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
| 3 | Mac: run the [controlled HTTPS probe](#controlled-https-probe) with the known digest. | Probe exits 0: an HTTP 200 response with the expected nonempty object arrived via the Mac’s loopback proxy. |
| 4 | Check path. | Require both the iPhone’s positive `pathAccepted` (`peerToPeer for peerWiFi`) before `dataLinkReady` for the same transfer **and independent corroboration that the active data connection used a peer interface**. An interface merely listed as available, an empty refusal list, or successful HTTPS is not corroboration. Follow [LINKS.md](../docs/LINKS.md) with infrastructure and USB excluded. If the selected route cannot be independently identified, record unknown; do not pass this step. Do not add or commit diagnostic logs. |
| 5 | Check egress. | The controlled endpoint logs a source address in the carrier's range, not the Mac's or a home network's. Do not commit the address. |
| 6 | Start a separate long-lived controlled HTTPS transfer through the same proxy, confirm bytes are still arriving, then turn cellular data off while it is in progress. | The transfer stops rather than completing over Wi-Fi, a fresh probe fails, and status reports no cellular. If the transfer finished before the toggle, mark inconclusive and repeat with a slower or longer object. |
| 7 | Mac: Disconnect. | Menu reads Not connected; `127.0.0.1:17890` refuses connections; Mac network settings unchanged (`scutil --nwi`, `netstat -rn` before and after). |
| 8 | Negative: unpaired Mac or revoked pairing. | No data path; iPhone shows no client; Mac reports Pairing required. |
| 9 | Negative: Bluetooth off on the Mac before Connect. | No connection over Wi-Fi or USB is attempted; Mac reports Bluetooth is off. |

## Controlled HTTPS probe

Use a small (at most 8 MiB) static HTTPS object you control, with no login, redirect, sensitive URL parameters or expiring link. Obtain its expected SHA-256 **independently of the download being tested**. Both apps must already be connected. On the Mac:

```sh
python3 evidence/tools/w1_probe.py "$CONTROLLED_HTTPS_URL" "$KNOWN_SHA256"
```

The probe uses curl with its startup file disabled, no proxy exclusions, normal TLS verification, and hostname-mode SOCKS5 on the fixed loopback port. It does not follow redirects. Only a size and verdict are printed; it deletes its temporary object. A matching digest proves the app-specific transfer check only: it does not prove where the phone resolved DNS, which radio was used, or which network carried the request to the server. Confirm steps 4 and 5 independently for the **same** transfer. After disconnecting, rerun the same probe: it must fail. Retain no raw URL, address, payload or log in the result sheet.

The tool itself can be exercised without a device: `python3 -B -m unittest discover -s evidence/tools -p 'test_w1_probe.py' -v` (Python 3, curl, openssl). These tests use a synthetic HTTPS/SOCKS listener on loopback, not Topspot or a carrier. They verify curl sends the test hostname over SOCKS despite a wildcard proxy exclusion, and reject a mismatched digest, a redirect and an unavailable proxy.

## Known gaps before this run

- Both schemes compile unsigned with Xcode 27.2. Signing, installation and the physical relay are separate gates.
- USB is wired on the Mac in source (`USBLink`, [USB.md](../docs/USB.md)) but untested; whether the sandboxed Mac app may reach usbmuxd is unknown. This run uses no cable; USB has its own trials.
- Open streams are meant to resume across a change of link (D11), but that is wired in source only and unproven; record whether a stream survives, do not assume it.
- Data links use wire version 2 (`topspot-data-v2`, D20): both apps must be built from the same commit.
- Locked-screen behavior is out of scope here (W2).
