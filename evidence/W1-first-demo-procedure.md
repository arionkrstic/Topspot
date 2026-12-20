# W1 · First device demonstration · procedure, not results · 2026-12-19

Nothing below has been run. It is the exact procedure for the first Topspot demonstration on the test pair (iPhone 17 Pro Max, M2 MacBook Air). Record results in `evidence/runs/YYYY-MM-DD-W1.md` from [the W1 template](templates/W1-first-demo.md), sanitized as [the trial protocol](README.md) requires.

## Build

1. On the Mac: in a clean checkout of the exact revision, record `git rev-parse HEAD`, `xcodebuild -version`, `swift --version` and `xcodegen --version`. Run `python3 tools/apple-smoke.py --device-sdk` before signing or installing anything. Stop if an unsigned SDK check fails.
2. `swift test --package-path Packages/TopspotCore` (expect the Linux CI count or more; record failures), then `swift build --package-path Packages/TopspotCore`, which compiles `TopspotBluetooth` and `TopspotNetwork` for the first time; fix and log any errors before continuing.
3. If the unsigned checks pass, run the confined Mac-only smoke (`python3 tools/tests/proxy-roundtrip/run.py`) before proceeding to the [first-build signing checklist](../docs/APPSTORE.md#first-build-on-a-mac--checklist) for an owner-attended run on both devices. Record exact errors, including entitlement or provisioning failures (L1.2), with identifiers and personal paths redacted.

## Preconditions

- Personal Hotspot off on the iPhone; confirm in Settings and record it.
- USB cable disconnected.
- Mac Wi-Fi on but not joined to any network the iPhone is on (ideally no shared access point at all). iPhone Wi-Fi on, cellular data on.
- Bluetooth on both. Topspot granted Bluetooth and Local Network permission on both.
- The owner authorizes the test pair, controlled HTTPS origin and a bounded cellular test transfer. The route and egress observations below are read-only. If an existing VPN, proxy, shared infrastructure path or debugging link prevents isolation, record that rather than reconfiguring it for this trial.

## Steps and pass criteria

Start with one foreground controlled proxy transfer. Do not register or start the routing helper or add a system SOCKS setting. If the fixed loopback proxy accepts the socket but never completes SOCKS negotiation, stop there; check listener → mux OPEN → gateway greeting → client reply before testing DNS or cellular egress. Keep disconnect and proxy refusal as the recovery observation; this preflight does not prove system routing or restore-after-crash.

| # | Action | Pass |
|---|---|---|
| 1 | iPhone: Start, then Pair a Mac. Mac: Pair an iPhone…, then Codes match on both. | Same six-digit code on both screens. Confirm on both. Both list the other as paired. |
| 2 | Mac: Connect with mode Auto. | Menu reaches Relay ready and names the actual transport, with Internet not verified until the separate controlled probe. A BLE fallback is not a peer Wi-Fi pass. |
| 3 | Mac: run the [controlled HTTPS probe](#controlled-https-probe) with the known digest. | Probe exits 0: an HTTP 200 response with the expected nonempty object arrived via the Mac’s loopback proxy. |
| 4 | Check the [active peer route](#active-peer-route) during step 3. | Require both `pathAccepted` (`peerToPeer for peerWiFi`) before `dataLinkReady` on the iPhone with no intervening loss/fallback, and a unique, active Topspot TCP flow on a peer interface delivering the controlled transfer to the Mac. |
| 5 | Check [carrier egress](#carrier-egress) for the same request. | The controlled TLS origin received that request from a source independently distinguishable as carrier egress, and iPhone cellular accounting for Topspot corroborates it. No raw source addresses in the result. |
| 6 | If separately authorized by the owner, start a separate, paced controlled HTTPS transfer through the same proxy, confirm bytes are still arriving, then have the owner turn cellular data off while it is in progress. | The active transfer stops rather than completing over Wi-Fi, a fresh probe fails, and status reports no cellular. If the transfer already ended, or the origin also stopped serving, mark inconclusive. Restore the original cellular setting after the test. If the owner hasn't authorized the toggle, mark not run. |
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

## Active peer route

1. On the Mac, identify the running Topspot app's PID in Activity Monitor (not a helper, the probe, or an app with the same name). With the connection ready and no other proxy users, start this built-in read-only socket view in a private Terminal; verify the flags with macOS's `man nettop` on the test build. Do not record the screen, pipe output to a file, inspect other processes, or use `sudo`. The live rows can contain addresses even with numeric display.

   ```sh
   /usr/bin/nettop -m tcp -p "$TOPSPOT_PID" -n -d -s 1 -J interface,state,bytes_in,bytes_out
   ```

2. Observe several quiet samples before the probe. Serve a non-sensitive, known object large enough to exceed quiet traffic but within the existing 8 MiB / 30 s limits. If the origin supports pacing, allow a window of several samples and confirm the transfer still completes before the timeout. Run only this probe. Match sustained inbound bytes on one established non-loopback Topspot socket with outbound bytes on the Topspot loopback socket while the object arrives; counters may differ because of framing and sample boundaries. Compare against quiet samples after the transfer. Stop the view. Do not preserve endpoints, process IDs or terminal output.
3. A matching socket reporting `awdl*` or `llw*` corroborates **peer Wi-Fi**; report its interface class, not the address. Require the ordered app events from step 4 as well. A socket clearly carrying the transfer on an infrastructure, tunnel or other non-peer interface fails the gate. Missing rows/columns, several plausible sockets, an interface change/fallback during the sample, too short a transfer, or disagreement between the observer and app with no clear outcome are `unknown` (not a pass). A loopback socket, Bonjour discovery, `scutil`/route-table entry, interface-wide byte totals or [`NWPath.availableInterfaces` / `usesInterfaceType`](https://developer.apple.com/documentation/network/nwpath/usesinterfacetype(_:)) do not identify the connection carrying this transfer on their own. This checks the OS-reported socket interface, not physical radio frames; `llw*` is not proof of AWDL specifically.

## Carrier egress

1. Before the probe, read the iPhone's **Topspot** cellular-data usage in Settings (see [Apple's instructions](https://support.apple.com/guide/iphone/view-or-change-cellular-data-settings-iph3dd5f213/ios)). Do not reset counters or change a setting for this observation. Return the app to the foreground, note a quiet interval, and run step 3 with no other Topspot traffic. Read the same per-app counter again shortly after. A visible increase consistent with the controlled object's order of magnitude and larger than idle/background drift is independent support. Accounting may be delayed or rounded; use a bounded repeat if needed. No exact equality is expected. A 5G/LTE indicator or a whole-device byte total does not supply this evidence.
2. Use an operator-controlled HTTPS origin that directly terminates the test TLS connection. Match the single request by its private one-use fixture path and time window, then check the **actual socket peer** at that origin. Do not accept forwarded headers, a CDN/proxy's peer address, or a generic "what is my IP" page. Compare the peer privately to a distinct, independently known carrier egress range and, where known, the existing Wi-Fi/Mac exit networks. Use carrier-published prefixes or locally available routing reference data such as a [RIPE RIS](https://ris.ripe.net/docs/ris-whois/) snapshot; do not submit a run's address to a lookup service, and retain only the classification. BGP origin shows who announces a prefix, not whether the iPhone used its modem. A shared mobile/fixed broadband prefix, ambiguous roaming/VPN egress, proxy/CDN fronting or an unmatched origin request is `unknown`.
3. Pass step 5 only when origin and iPhone observations support each other for the same controlled request. A clearly identified Wi-Fi/noncarrier egress for that request fails the gate; if either leg is missing, too coarse, contradictory or ambiguous, mark `unknown`, not a pass. Step 6 independently tests **no fallback for this active flow and a fresh TCP probe**. Do not use a transfer timeout/offline badge by itself as positive proof of cellular egress, or generalize this HTTPS result to UDP, the system resolver, billing classification or all apps.

## Known gaps before this run

- Earlier revisions compiled unsigned with Xcode 27.2. Rerun the unsigned gate for the exact revision you intend to test. Signing, installation and the physical relay are separate gates.
- USB is wired on the Mac in source (`USBLink`, [USB.md](../docs/USB.md)) but untested; whether the sandboxed Mac app may reach usbmuxd is unknown. This run uses no cable; USB has its own trials.
- Open streams are meant to resume across a change of link (D11), but that is wired in source only and unproven; record whether a stream survives, do not assume it.
- Data links use wire version 2 (`topspot-data-v2`, D20): both apps must be built from the same commit.
- Locked-screen behavior is out of scope here (W2).
