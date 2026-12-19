# Topspot · work board · 2026-12-19

**Active:** No live session. Paused claims, resume in this order:
- `B1.1 + D1.1 (logic) | Claude | claude/topspot-foundation-yctv24 | Packages/TopspotCore/, .github/workflows/topspot-core.yml | 81/81 logic tests pass on Linux CI at 5e870fd | S1.1 session keys once the swift-crypto decision is made | TopspotBluetooth never compiled: no Apple SDK, macOS runner declined for now`
- `A1.1 | Claude | same branch | docs/UPSTREAM.md | minimal graph recorded | N1 target isolation on a Mac | Mac toolchain`
- `L1.1 | Claude | same branch | docs/UPSTREAM.md | capability table recorded | L1.2 foreground echo on Personal Team | Mac and devices`

**Next:** S1.1 authenticated session keys for the BLE link (decide on swift-crypto for Linux tests first). N1 Topspot app targets linking TopspotCore and TopspotBluetooth without Vendor/VPNEngines.

**Then:** N1 isolate the no-hotspot scheme. T1 add instrumentation. S1 + B1.1 implement authenticated BLE control before W1 traffic. Begin with a deterministic Swift session test after the scoped graph review. [Execution order](../ROADMAP.md) · [Live checks](../README.md#roadmap).

**Waiting:** A1.2 needs a reviewed graph and Mac toolchain. W2 needs physical devices and a supported host. B2 requires B1 data evidence. iPad and Wi-Fi Aware deferred.

**Done:** P0 per-commit work logging and BLE-first control policy; fork, baseline, source map, roadmap, test protocol and handoff. Last verified upstream: `c5096ae`. No runtime claims.

Claim format: `ID | owner | branch | paths | last verified | next check | blocker`. Leave precise resume instructions on interruption.
