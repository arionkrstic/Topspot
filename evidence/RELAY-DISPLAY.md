# R1.1 · Background traffic and VPN checks · 2026-12-21

Local development over `9796b84`. Not built with Apple SDKs or installed. The previous [foreground acceptance](FOREGROUND-ROUTING.md) does not cover these changes.

## Reproduce on Linux

```sh
bash tools/tests/relay-display/test.sh
python3 tools/tests/test-relay-monitor.py
bash tools/tests/vpn-link/test.sh
python3 tools/test-native-coexistence.py
python3 tools/tests/test_overnight_l5_routing_gates.py
python3 tools/tests/topspot-ios/gateway-mux/test.py
python3 tools/tests/topspot-ios/gateway-handoff/test.py
bash tools/tests/topspot-ios/gateway-lifecycle/test.sh
bash tools/tests/topspot-ios/activity/test.sh
```

- The display tests exercise the movie state and background counters using controlled timestamps. A separate executable compiles the production controller’s departure, expiration, return and sampling prefix with inert UIKit and counter boundaries. It checks repeated notifications, denied and stale requests and a foreground callback before the scene becomes active. It does not instantiate AVKit. The Python checks inspect source and build settings, not generated projects.
- The link tests use simulated interface commands and a real unprivileged child pipe. The coexistence suite uses synthetic route tables and loopback DNS only. No interface was created. The handoff fixture moved 339,909 bytes through two muxes and resumed a partially consumed SOCKS greeting with no egress. Swift 5 reported concurrency warnings in the unchanged upstream mux.
- The first gateway-mux build failed on both base and candidate because its adapter lacked `awaitingTrafficAfterReturn`. Updating the fixture and checking the warning survives ordinary refresh but clears on link retirement restored the test.

## Direct iPhone build only

Traffic PiP creates video from aggregate rates after an explicit tap; no audio samples are generated. Expansion requests the existing Pocket Mode warning, not automatic dimming. Pocket Mode is foreground-only. Closing, interruption and link loss must release the monitor without stopping the gateway. A visible window or animated graph does not establish Internet availability.

Diagnostics → Last time in background is local and not exported. It uses the existing sampler, no new observation timer. A reading counts as progress only if relay bytes increased without a counter reset within five seconds. PiP and data-protection counts independently require both sample endpoints in that state and neither in the finite completion grant. They can overlap. The longest gap includes departure and return; no callback is different from a callback with no traffic. A protected-data signal is not an exact screen-lock timestamp. These observations do not prove why a gap occurred or that the Mac received a response.

## Mac direct build

The existing bounded observation now records whether up, ordinary interfaces have candidate addresses (`none`, `v4`, `v6`, `dual`, `unknown`), independently of the default route. No address or interface name is added to the log. This is not the provider’s own connectivity verdict. The earlier offline reports do not identify a cause. The synthetic link experiment is excluded from both build specifications. Do not enable it for normal testing. It needs separate review of root launch, fresh identity, conflict handling, teardown and recovery from forced exit. No device resolver or VPN route protection was relaxed.

## Remaining checks, with device access and separate routing approval

1. Generate both projects separately; inspect the generated phone background modes and compile both profiles including the widget and helper. Verify the experimental link flag is absent. Keep the last signed builds available for rollback. Do not infer installation from compilation.
2. Keep Wi-Fi associated, Personal Hotspot off and existing VPN settings intact. Establish normal DNS, HTTPS and known authorized private-peer reachability before Connect. Have a local Disconnect available. Repeat with ordinary Mac apps; verify the phone path independently of a green badge.
3. Compare the same stream of fresh requests with the phone foreground, switched away without PiP, then with PiP. Include an idle interval and a new request after the transfer grace period. Compare Mac timestamps against the local counters before starting another trial. Check music before, during and after start, pause, expansion, interruption and close. Verify Cancel and Pocket Mode brightness restoration. Run lock/unlock separately.
4. Observe protected DNS and peer traffic past five minutes, both by name and numeric address. Correlate with ordinary address availability, original default, VPN packet direction and resolver binding. Stop on loss of protections; verify ordinary Wi-Fi, DNS, private access and route cleanup after Disconnect. Never replace private DNS with a public fallback.

Rollback: disable the monitor by using the prior direct source, not by editing device settings. No newer installation is implied by this record.
