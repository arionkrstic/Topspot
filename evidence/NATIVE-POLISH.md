# R1.1 · Native app polish · 2026-12-23

Base `3e3a4502370b8e35f5050ac283ff394469937402`, branch `dot/topspot-polish-3e3a450`.
Linux evidence only: Swift 6.2.4, synthetic controller fixtures and local loopback
where used by the existing tests. No installed apps, helper registration, external
traffic, Apple SDK type checks, or device observations.

## Changes and fail-first evidence

- **iPhone:** The relay home starts with state, next action, and Start Relay or
  confirmed Stop Relay. Pairing and display actions are separate; diagnostics,
  actual transport and traffic totals are in Details. The old traffic rows
  advertised current rates after the relay went offline. The shipping row builder
  now withholds rates while retaining cumulative totals. The six-check regression
  failed on the pinned base. Pocket Mode keeps the unlocked-device warning,
  scrollable consent, explicit Cancel, and VoiceOver escape. Large-text Live
  Activity prioritizes status over decorative elements.
- **Mac:** The menu and status icon share the same profile-aware presentation.
  Standard no longer calls a working local SOCKS relay a failed system route or
  offers routing-only recovery. Direct still marks Internet proof separately
  and keeps the existing DNS and VPN protections. Preferred and actual transport,
  local listener recovery, and Disconnect are findable without opening Advanced.
  The new ready-Standard case failed on the old presenter.
- **Live Activity:** The displayed refresh ticket remains valid during a queued
  update. Only the last submitted and in-flight cards may supply a ticket; pending
  cards cannot, and the current session, original observation age, cooldown and
  single-use checks still apply. A delayed ActivityKit double using the shipping
  publisher reproduced a refused refresh on base and exactly one read with the fix.
- **Mac lifecycle:** Keep route ownership during a healthy BLE/peer Wi-Fi handoff
  while requiring fresh Internet proof for the new relay. True data loss still
  requests cleanup. Re-evaluate opt-in Keep Awake as the usable relay changes,
  not only when the controller emits a new status. Recheck helper removal at the
  moment of confirmation and show restoration checks only for matching ownership
  receipts. Regression uses production adapter methods with inert hardware doubles.
- **Auto policy:** Clear stale demand and dwell on loss of a data transport, even
  when the same transport rebinds. Do not reset a surviving data link simply
  because control is reconnecting. Two real state-machine tests failed on the
  base and pass with one source of truth for policy's active transport.

## Independent review follow-up

The first integrated snapshot passed portable checks, but independent review
found three issues that those checks did not cover:

1. Mac Connect could partially start a relay during asynchronous helper removal
   without registering a route intent. The action now rejects before any side
   effect, and the menu reports removal without suggesting Connect or Retry.
2. Direct Retry could retire a healthy in-flight handoff. The route session
   now gates Retry on an actionable state, preserves a bounded healthy hold,
   and notifies observers when retry becomes possible without hiding the
   underlying error or approval state.
3. iPhone Details could show a cached rate after a rebind or cellular recovery.
   Current rates now require a fresh interval from a live data path after
   a cellular, transport, or connection boundary. Totals stay cumulative.
   PiP invalidates scope-bound measurements without changing the player's
   lifetime or the Pocket Mode consent. The Live Activity already respected
   the first interval in a new scope; the earlier ticket fix is separate.

Mac pairing also labels each digit individually, retaining leading zeros.
The affected owners verified the new targeted fixtures with inert boundaries.
The independent reviewer rechecked the final source and test trees, reran
the held-handoff replay and real iPhone adapter/rate-row fixtures, and found
no remaining blocker in the scope of that review.

## Verified result

- **817** Swift package tests passed (815 on the pinned baseline).
- **21** additional portable entry points passed, including **197**
  route coexistence assertions, **49** Mac handoff/recovery assertions,
  both Mac profile presentation fixtures, phone guidance and rate-row
  regressions, profile settings, monitor and ActivityKit doubles, helper and
  IPv4/IPv6 loopback DNS fixtures, and progress gates. These counts overlap
  the entry points; do not add them together.
- Both iOS and macOS build configurations and the widget were parsed for Apple
  targets. Parsing does not type-check SwiftUI or validate an Apple build.
- Standard/Direct build settings and disabled experimental helper are unchanged.
  No wire, dependency, entitlement, deployment, permission, or signing edits.


## Run the checks

```sh
swift test --package-path Packages/TopspotCore
sh tools/tests/topspot-ios/gateway-readout/test.sh
sh tools/tests/topspot-ios/activity/test.sh
sh tools/tests/topspot-macos/native-menu/test.sh
python3 tools/tests/topspot-macos/relay-handoff/run.py
python3 tools/tests/test-mac-removal.py
python3 tools/test-native-coexistence.py
python3 tools/tests/dns-startup/run.py
python3 tools/tests/test-routing-helper-client.py
python3 tools/test_apple_smoke.py
python3 agents/test_progress.py
```

Keep the experimental VPN helper disabled. On an isolated macOS runner, the
next command is `python3 tools/apple-smoke.py --device-sdk`. Then inspect small
and large Dynamic Type, VoiceOver, keyboard navigation, listener failure, and
Standard versus Direct UI. Actual route, PiP/music, Lock Screen and brightness
behavior remain separate attended device tests. Use the pinned base for a source
rollback; do not change the published base branch.
