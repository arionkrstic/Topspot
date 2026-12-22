# R1.1 · Native Connect lifecycle candidate

Base: `a6c32d0`. This record covers app orchestration only. A candidate build is
not evidence that the helper was signed, approved, installed or activated. No
system routing, external probe, credentials, radio or hardware was used here.

## Shipping entry points

- Mac **Connect** arms one in-memory intent; no automatic OS change on launch.
  The driver waits for the selected phone's authenticated data path, an attached
  nonsuspended mux, and the app-owned loopback listener. The local SOCKS method
  check requires the expected two-byte reply from the phone. No external host
  is included in that greeting.
- Only after the local check may a native-enabled build request normal macOS
  approval. Pending approval is not activation. A retry performs a new local
  check. Failure before a mutating helper call doesn't mark macOS as modified.
- Helper activation and a successful routed Internet check are different states.
  For the latter the app performs a bounded, ordinary HTTPS canary with inherited
  proxy policy. It rejects cached, redirected, proxied, malformed, oversized or
  unattributed responses. A fallback target avoids dependence on one site's
  availability. Only source address evidence attributable to the helper's exact
  interface name and index can turn the route indicator green. This is evidence
  for one request, **not** proof of carrier accounting, all traffic or Tailscale.
- The ownership heartbeat does not depend on the canary sites and has no arbitrary
  60-second session ceiling. The coordinator starts another check 60 seconds
  after a success, with a 20-second deadline. It clears verified status while
  checking. Transient failures after success retry after 30 seconds without
  reinstalling routes. Initial failures and attribution failures request cleanup. A short authenticated handoff
  retains the owned interface but clears Internet proof; a stalled handoff or
  lost relay requests removal. Sleep relinquishes the route. Wake cannot create
  permission or bypass pending cleanup.
- Disconnect invalidates the attempt before asking the helper to stop. Late
  completions can't reactivate it. Interface disappearance and the absence of
  the specific service's base and supplemental configuration keys are checked
  separately. If begin may have reached the helper but its receipt was lost,
  the app cannot certify restoration or automatically reapply the route.
  Manually unregistering the helper is not proof of restored networking.

## Repeatable controlled checks

Run at the repository root, with a Swift 6.2 toolchain:

```sh
out="$(mktemp -d)"
swiftc Packages/TopspotCore/Sources/TopspotCore/NativeRouteSession.swift \
  tools/native-route-fixture/main.swift -o "$out/native-route-fixture"
"$out/native-route-fixture"
```

52 assertions passed on Linux. The fixture calls the same lifecycle implementation
used by the client, through inert effects. Cases include: granted/denied/pending
approval, stale permission and callbacks, partial activation, no receipt,
missed heartbeats, non-attributed HTTPS, aging proof, explicit recheck, bounded
handoff, sleep/wake, cleanup quarantine and candidate-disabled behavior.
The Mac Swift source also passed a parser check. The fixture does **not** prove
Network.framework socket behavior, Apple SDK compilation, signed XPC, route or
DNS ownership in the actual OS, successful Internet access, or cleanup on a
physical Mac. Follow the integrated build and attended validation gates separately.
Rollback: disable the candidate flag before building; on a previously activated
Mac, intentionally Disconnect and verify restoration before replacing the binary.
