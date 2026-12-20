# Native routing checkpoint · 2026-12-20

## What Connect does

Normal builds still connect the authenticated local relay. They **do not** register the helper or take over ordinary browsing. The native compile-only profile exercises the future Connect/Disconnect wiring in both Mac targets. It is not a runtime installation profile.

The app is sandboxed, while the candidate daemon is not. [Apple documents that macOS 14.2 and later do not allow that registration combination](https://developer.apple.com/documentation/macos-release-notes/macos-14_2-release-notes). The staged code leaves the sandbox and standard approval requirements intact. A successful unsigned build does not remove this blocker.

## What changed

- **Forwarding engine.** Adapts the inherited virtual-interface, linked Hev forwarding, and temporary macOS service patterns. Holds no persistent Wi-Fi SOCKS preference. No inherited hotspot guard, global recovery sweep, or synthetic keepalive interface was adopted.
- **Service lifecycle.** The candidate uses a renewable check for a live authorized owner and a bounded startup, not a 60-second total session limit. It reports unconfirmed restoration if the interface identity was never acknowledged or independently observed. It does not claim to detect every case of a hung but still-live forwarding worker.
- **Preflight.** An app-owned SOCKS greeting, macOS approval, interface activation, DNS response, and route-attributed HTTPS response are separate observations. An ordinary direct Wi-Fi response is not proof of routed Internet. The previously reported generic failure could represent several of those conditions; the report did not establish a single cause.
- **Transport.** An expired late candidate can no longer displace a working link. A compatible phone can report a failed specific peer proposal over authenticated control, so the Mac can start fallback without waiting for a separate socket event. Neither fix establishes why the physical peer link changed to an unknown path near ten seconds. Unknown paths are still not admitted.
- **Coexistence.** The planner preserves more-specific private routes and scoped resolver paths or reports a conflict; it will not silently replace another full-tunnel policy. No real Tailscale setup, MagicDNS, or exit-node behavior was verified.

## Evidence and how to check

- XcodeGen 2.49.1 generated the expected APPL/APPL/XPC! metadata and iPhone session URL. Xcode 27.2 compiled the integrated Mac candidate and relay app unsigned in a disposable checkout. iPhone/Simulator checks are compile-only, never physical runs.
- The portable Swift package ran 809 tests; separate controlled checks exercised engine setup and rollback, 66 coexistence assertions, the helper client, menu state and export, and exact-byte traffic across failed candidate/discovery churn. No approved helper was installed, registered, or started, and no live settings were changed.
- Run `python3 tools/apple-smoke.py --device-sdk` on checked-out main for the ordinary unsigned build, then use [the explicit foreground relay procedure](W1-first-demo-procedure.md) if rechecking the existing signed relay. `--native-routing` additionally tests compiler wiring only; do not install or try to run that profile. [See the signed routing gates](../docs/NATIVE-MAC-CHECK.md) for a future deployment configuration Apple supports.
- Physical pairing, routed Safari traffic, Tailscale reachability, healthy idle versus a hung worker, matched before/after route and resolver observations, and hardware teardown must still be verified for the new path. No system or carrier classification claim follows from the controlled results.
