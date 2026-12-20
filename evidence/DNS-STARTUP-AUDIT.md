# R1.1 · Mac DNS startup audit · a445a34

## Follow-up on local main

Swift 6.4.3 on Linux, loopback only. Replaying the original one-second exchange at a445a34 passed an immediate SOA and failed first-packet loss, SOA NOTIMP and a 1.1 s delay. The revised helper staggers SOA and example.org IN A on the same selected resolver, shares three seconds across up to three selected servers, and rechecks route ownership and child liveness before success. No new DNS provider. This tests resolver readiness, not Internet access.

`python3 tools/tests/dns-startup/run.py` passed six cases including refusal and silence (both correctly offline); `python3 tools/test-native-coexistence.py` passed 86 assertions and `python3 tools/tests/restore-dns/test_attended.py` passed 23 diagnostic checks. First integration exposed a fixture using a reserved documentation address as a positive public answer; use public-shaped wire bytes only for the success case and explicitly reject the reserved range. No queries leave loopback. Build the updated direct target on Mac and run the attended handoff next. The earlier phone timeout and cleanup receipt gap remain open.

## Baseline review at a445a34

Static review of direct Connect (D34), not the historical trial or sandboxed app. No runtime, installation or network checks. See [DNS comparison](PASSTHROUGH-RESTORE-DNS.md) and [restore handoff](PASSTHROUGH-RESTORE-HANDOFF.md).

**DNS can flow before activation replies. No circular wait found.** `ClientController` attaches the authenticated mux to `LocalProxy` and starts the listener. `NativeRouteSession.start` requires relay ready, a SOCKS greeting and helper preparation. `RouteTrial.activate` awaits asynchronous XPC, leaving the Mac main queue available for accepts. `LocalProxy` opens streams on its own queue against the active mux, not the route phase. The greeting proves method selection, not DNS.

`RoutingHelper/main.swift` serializes setup. `PassthroughRouteEngineAdapter.start` preflights, then `TunnelEngine.start` configures utun, spawns the independent Hev child, watches for early exit (0.6 s), adds four split routes and publishes temporary service keys **before** election and resolver verification. Numeric UDP/53 to virtual DNS can therefore traverse utun → Hev (`udp: 'tcp'`) → loopback SOCKS command 5 → mux → phone device resolver. No Mac hostname lookup or helper reply is needed. Preserved VPN DNS instead uses its independent route; success there need not exercise Hev. The socket is not interface-bound: inventory checks are snapshots, not proof of packet path.

## Timing and failure consequences

- Greeting guard 10 s; preparation requires greeting age <10 s. The 12 s preparation timer is scheduled after synchronous `prepare` returns and cannot interrupt it. Activation guard 36 s spans identify (5 s) and start (28 s). **Helper setup alarm 25 s** replaces the launch alarm (20 s); expiry requests teardown, not another usable probe window.
- Preflight inventory 4 s + child grace 0.6 s + election 3 s + fresh inventory 4 s = 11.6 s nominal before DNS, excluding staging, publication and six synchronous `waitUntilExit` commands without individual deadlines. Failure stops the child before replying (2 s graceful, up to 2 s after kill). Stop queues behind setup; `requestEnd` independently forces exit after 6 s. No fixed DNS duration guarantees completion.
- **Keep 3 s aggregate for wire probes**, not per question or server. Recommend `min(probeStart + 3 s, helperSetupStart + 20 s)` on one continuous clock (reserve 4 s cleanup + 1 s margin); fail if exhausted. Share across up to three selected servers, reserving time for same-server A after SOA; never switch to an unrelated resolver. At this revision one virtual server gets only 1 s, less than even the mux registration allowance (2 s; method 8 s). A cold path can time out without deadlock. Clamp the fixed 75 ms poll to remaining time and recheck before send and accepting success; otherwise late replies can pass. Recheck child liveness before acknowledging: the current guard precedes both checks.
- Only success starts the 15 s owner lease, pulses (3 s after prior success, 5 s renew XPC) and separate routed HTTPS verification. Loss during activation retires the attempt, not the 1.5 s installed-route handoff. **Retry trap:** identify records a service UUID before start, but `RouteTrial` obtains an interface receipt only on success. DNS failure triggers adapter rollback yet `NativeRouteSession.retire` marks cleanup unverified with nil interface. Restoration cannot match a receipt, blocking retry/connect. This is a safety latch, not a stalled SOCKS queue. Require independent cleanup evidence; do not clear it on timeout alone.

## Repeatable verification

From repository root, replay the static trace without running the product:

```sh
git grep -nE 'proxy\.mux|endpoint.start|mux.open|await call|activationServiceID|receipt\(|cleanupUnverified|io.after' a445a34 -- Topspot/macOS Packages/TopspotCore/Sources/TopspotCore/NativeRouteSession.swift
git grep -nE 'alarm\(|requestEnd|engine.start|waitUntilExit|waitForExit|publish\(|validateInitialActivation|verifyResolverResponse|deadline|poll\(' a445a34 -- Topspot/RoutingHelper macOS/Helper
```

Integration checks (not run): extend `tools/native-coexistence-fixtures/main.swift` with scripted clock/exchange cases: SOA success skips A; silence then valid same-server A succeeds; wrong ID/type, late answers and all-silent three-server runs fail within one budget; exhausted setup sends nothing. Run `python3 tools/test-native-coexistence.py` for fixture coverage. With fake route effects, hold activation pending, drop relay or return DNS failure after identify, then deliver stale success: expect invalidation, no pulse/HTTPS and no automatic retry without verified restoration. None proves real system DNS, phone egress or physical rollback.
