# Activity and status checks

From the repository root, run:

```sh
sh tools/tests/topspot-ios/activity/test.sh
```

Requires a Swift 6.2 compiler; the script uses Swift language mode 5 like the app target.
If Swift is installed outside PATH, use `SWIFTC=/path/to/swiftc sh tools/tests/topspot-ios/activity/test.sh`.
No package resolution, network access, Apple ID, Xcode project generation or installation is needed.
The script builds in a temporary directory and stops at the first failing fixture.

| Fixture | Evidence |
|---|---|
| Session and observation | Exact read-only URL, current generation, replay, expiry, tap cooldown, loss and replacement |
| App publisher | Loss of control before the scheduled SDK call, with the same activity ID: old ready status is discarded; current waiting status is submitted. |
| Delivery | One in-flight and one queued observation, skipped SDK submissions, timeout and out-of-order duplicate completions |
| Widget readout | Paths, freshness, invalid input, stale accessibility labels, known zero versus missing rate |
| Relay mark | 16–26pt central clearance and stroke/transfer point dimensions |
| Rate provenance | Real model projections across initial baseline, idle, peer replacement, handoff and suspension |
| Phone / Mac (two fixtures) | Control-only, relay-ready, recovering, no-cellular, stopped; no claim of verified Internet or system routing |

These tests run deterministic Swift logic, not ActivityKit, the App Intent dispatcher, VoiceOver or a device.
Use a separate Apple build and OS evidence for those claims. Synthetic geometry is not a Lock Screen screenshot.
