# R1.1 · Native refinement · 2026-12-23

Starting revision: `592b5caac32b813a3e61ff965df46b62ffc25924` on the native
polish branch. Return branch: `dot/topspot-refine-592b5ca`. The tests below are
portable Linux checks or Apple-target syntax parsing, not Apple SDK builds,
rendering, device validation or system networking. No personal computer,
helper activation or settings change was used.

## What changed

- **iPhone pairing:** Present the real invitation and exchange phase. Pairing
  is local, so first use does not require starting the relay or having cellular
  data. Give permission-specific recovery, replace expired instructions with
  an explicit new invitation, and leave the digits visible after confirmation
  without showing inert approval buttons. The code gets a large-text fallback
  and a single accessible label; the existing two-device confirmation remains.
- **Mac menu:** Surface actual Bluetooth availability while no session is
  running, and distinguish waiting for the other confirmation from the local
  code choice. Restore a meaningful Cancel action while waiting. Direct
  routing restoration points to Network settings, not the helper approval
  panel. Device names can wrap and actions identify their phone to accessibility
  clients. Standard still reports the local SOCKS relay, not native routing.
- **Phone lifecycle:** Treat sampling gaps and counter resets as an unavailable
  interval, not stale throughput or measured zero. Apply the same interval
  rule to phone rows and PiP, including a fresh baseline for ActivityKit.
  Retire the monitor on actual live-connection loss or replacement even if
  SwiftUI does not redraw. Healthy handoff and control grace retain playback.
- **Mac USB lifecycle:** Ignore listener and retry callbacks retired with an
  old watcher; repeated start no longer invalidates a healthy subscription.
  The same inert fixture failed seven assertions on the base and passed all
  fourteen after the change. A matching reused device ID does not make an
  old detach current. No retry window, ownership or DNS/VPN policy was widened.
- **Auto and build verification:** Preserve the control RTT as a diagnostic,
  but do not use an old path's delay to immediately switch away from fresh
  BLE. A slow fresh probe still contributes. `--device-sdk` now selects the
  generated Standard and Direct projects for Mac, generic iPhone Simulator,
  and generic iPhoneOS. Inspect the built profile's metadata for each
  destination. Portable command and bundle fixtures are not an SDK result.

## Run the checks

```sh
swift test --package-path Packages/TopspotCore
python3 tools/test_apple_smoke.py
sh tools/tests/topspot-ios/gateway-readout/test.sh
sh tools/tests/relay-display/test.sh
sh tools/tests/topspot-ios/activity/test.sh
sh tools/tests/topspot-macos/native-menu/test.sh
python3 tools/tests/topspot-macos/relay-handoff/run.py
python3 tools/tests/topspot-macos/usb-watch/run.py
python3 tools/test-native-coexistence.py
python3 tools/tests/dns-startup/run.py
python3 tools/tests/test-routing-helper-client.py
python3 agents/test_progress.py
```

Baseline: 817 package tests and 21 other portable entry points, including 197
coexistence assertions, passed. The final counts below overlap their entry
points; do not add the numbers together.

## Independent review and final verification

The independent reviewer identified two conflicting pairing instructions.
The invitation now names the existing Advanced path when the Mac already has
a phone. The active pairing prompt suppresses obsolete generic setup hints
without removing relay status or Stop; the existing invitation deadline
refreshes both surfaces. The reviewer rechecked the corrected source and
fixture tree, replayed both regressions, and reported no remaining blocker.
One non-blocking copy difference remains: the normal headline can say
“Pair a Mac” after expiry, while the adjacent retry reads “Invite Mac again.”

- **818 Swift package tests** and **22 other portable entry points** passed.
- Included **197** coexistence assertions, **52** controlled Mac app-state
  assertions, **14** USB watcher assertions, IPv4/IPv6 loopback DNS fixtures,
  **24** Apple build-tool fixtures, and **eight** activity/gateway/menu fixtures.
- Mac menu: **484** combinations, **29** Standard and **32** Direct profile
  assertions, and **9** pairing-controller checks. Phone: **22** guidance
  checks, **27** pairing projection cases, **4** traffic rows and a replay of
  shipping controller methods with inert boundaries.
- Both iPhone configurations, both Mac configurations, and the widget passed
  Apple-target syntax parsing. SDK type-check, menus/rendered layout, keyboard
  shortcuts, VoiceOver, AVKit behavior and hardware remain unverified.
- No protocol, entitlement, dependency, signing or protected DNS/VPN policy
  change. The disabled VPN experiment remains disabled.

## Next Apple check

On a separately available isolated Mac with Xcode and XcodeGen, use a clean
checkout of this branch and run `python3 tools/apple-smoke.py --device-sdk`.
That selects six unsigned profile/destination checks; it does not install,
launch, provision, connect a phone or authorize routing. Then, under separately
authorized conditions, inspect the two apps at large text sizes, confirm
VoiceOver and keyboard behavior, check pairing recovery with radio permission
denied or an expired invite, and test actual cable reconnect. Confirm PiP
alongside real music, brightness restoration and protected routing separately.
Keep the experimental VPN helper disabled. For a source rollback use the
pinned starting revision without rewriting the base branch.
