# Passthrough restore: independent acceptance

Engineering baseline: `8237b9d2cb1429047cb87af52d341bc33b19d182`; fork reference: `c5096aef10e6503a26e3ed9f977a47b51f412022`. At baseline the inherited `macOS/Helper/TunnelEngine.swift` was byte-identical to the fork; nevertheless `Topspot.yml` put `Topspot/RoutingHelper/Tunnel.swift`, not the inherited engine, into the helper, and `RouteService.startNativeSession` invoked `TrialTunnel.start()`. This is the first reproducible failure. It is not proof that DNS caused an earlier real-world incident.

## Offline gates

1. Read the current upstream diff: `git diff c5096aef10e6503a26e3ed9f977a47b51f412022 -- macOS/Helper/TunnelEngine.swift macOS/Helper/EngineProcess.swift`. Match every intentional deviation to the routing handoff; never assume unchanged solely from a path.
2. From the repo run `python3 -B evidence/tools/test_restore_membership.py` and `python3 -B evidence/tools/test_system_route_probe.py`. Both are synthetic and cause no network calls, registrations or settings changes.
3. Generate the reviewed direct project and build into fresh DerivedData. Read the resulting **Debug** product without launching it:

   ```sh
   python3 -B evidence/tools/restore_membership.py \
     "$HELPER_SWIFT_FILELIST" \
     "$APP/Contents/MacOS/TopspotRouting"
   ```

   Set the first argument to the same build's `TopspotRouting.build/Objects-normal/arm64/TopspotRouting.SwiftFileList`; do not mix releases. The checker requires the two single-sourced originals, excludes the old fixture-only Tunnel.swift and rejects defined symbols from TrialTunnel, and checks defined arm64 Swift methods and Hev's linked entry point. A passing build or source check does not mean any service was installed or received a Connect call. A safe, unprivileged engine self-check is not a runtime route receipt either.

## Shortest meaningful physical trial (requires separate permission)

- Use both compatible test builds, first with the known working phone relay. Confirm owner approval for signing/installation, registering the specific helper, the temporary network change, the destination and bounded cellular data; cancel if the normal recovery path is missing. Verify the signed host/helper identities locally. Do not upload signing details. Do not disable VPNs or change unrelated interfaces to force a pass.
- Keep Personal Hotspot off. Arrange a single allowed direct link to the phone with **no alternate ordinary Mac Internet route**. Confirm the baseline request to a fresh public test resource fails before Connect; otherwise stop. This prerequisite should be arranged by the owner, never by sweeping routes from a script. Prepare a small nonempty immutable object on a **controlled public HTTPS origin**, its independently known SHA-256, a one-use public DNS name with valid TLS, and no redirect/CDN/intermediary. Use a different fresh name per run to distinguish cached DNS.
- Record private before/after route, system resolver, proxy, service and existing VPN state. On the phone, observe cellular-only egress for this specific request; on the Mac click **Connect**, collect the activation receipt and identify its exact owned utun. An unknown interface or a pending approval is not Internet. Check that only the intended phone link was selected.
- From a normal Mac terminal without proxy variables, no SOCKS software and no app-specific network extension, run **once** (the tool itself also eliminates inherited proxy and custom CA settings):

   ```sh
   python3 -B evidence/tools/system_route_probe.py --attended "$CONTROLLED_URL" "$KNOWN_SHA256" "$OWNED_UTUN"
   ```

   The probe first rejects an active or unreadable system proxy, proxy auto-discovery or PAC (global or scoped) and rechecks after the transfer; it never bypasses a managed proxy policy. This uses the standard macOS resolver for the hostname, then Apple's curl with normal name resolution and TLS; it does not force an IP, bind an interface, change DNS or use SOCKS. It refuses non-200, mismatched/empty/oversized bodies, and a local transfer source outside the expected interface. It requires the interface index and source address to survive the test. `getaddrinfo` and curl have separate deadlines; no automatic retries. If the user wants GUI confirmation as well, make a separate, authorized normal Safari request to a newly minted controlled URL and corroborate that request's body and phone path independently.
- On the origin and phone, correlate that same request/time, phone cellular activity and observed egress class as described in the [W1 evidence procedure](W1-first-demo-procedure.md). A Mac source on the utun, a phone status icon, or a destination's public IP alone cannot establish the complete path. Never commit hostnames, request tokens, addresses, personal paths, identifiers, private logs or provider account details.
- Click **Disconnect**, confirm the exact owned child/service/interface and DNS disappear, and independently compare the original ordinary route, proxy, split-DNS, and unrelated VPN state. A changed baseline or unknown cleanup is failure/incomplete; stop, use the app's documented owner-scoped recovery path, and do not re-run until resolved. Never kill by name or delete routes by prefix. Record reconnect, phone loss, helper loss, app exit, and sleep independently. Exercise fixes only after the first boundary failing the same workload is identified.

| Record separately | Evidence for a pass |
|---|---|
| Runtime identity | Signed host and actual authenticated helper receipt identifying upstream engine/child; real app Connect (not source/nm alone). |
| macOS DNS and ordinary TCP/HTTPS | Fresh public hostname → system resolution; unproxied HTTP 200 and known body digest; actual local source attributed. |
| iPhone cellular/underlay | Same trial corroborated at origin and phone; record BLE vs peer Wi-Fi vs USB separately. |
| Generic UDP / QUIC / IPv6 | Separate controlled, supported destination and family/protocol evidence; do not infer from HTTPS over IPv4 or a DNS packet. |
| Disconnect and adverse conditions | Owned resources removed and unrelated resolver/routes/proxy/VPN preserved; mark each untested case separately. |

A fixture, SDK build, script, or direct SOCKS control cannot close these physical gates. Report 'not run' or 'blocked' rather than defaulting missing evidence to success.
