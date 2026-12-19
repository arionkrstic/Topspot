# Topspot · work board · 2026-12-19

**Active:** No live session. Paused claims on `claude/topspot-foundation-yctv24` (last pushed work verified at 0d946e4, 109/109 Linux tests):
- `S1.1 | Claude | same branch | Packages/TopspotCore/Sources/TopspotSecurity/ | Noise KK control and data-link binding, SAS pairing; Linux CI only | pairing flow added, CI pending; then Keychain store on a Mac | no Apple SDK`
- `B1.1 + D1.1 (logic) | Claude | same branch | Packages/TopspotCore/ | session, gateway, policy, framing, driver pass CI | compile TopspotBluetooth on a Mac, wire ControlCentral to SessionDriver | macOS runner declined for now`
- `A1.1 / L1.1 | Claude | same branch | docs/UPSTREAM.md | graph and capability table recorded | N1 targets and L1.2 foreground echo | Mac and devices`

**Next:** N1 Topspot app targets linking the Topspot packages without Vendor/VPNEngines (Mac needed). Linux-only fallback: pairing attempt limits and confirmation state machine. M1 per D09.

**Then:** N1 isolate the no-hotspot scheme. T1 add instrumentation. S1 + B1.1 implement authenticated BLE control before W1 traffic. Begin with a deterministic Swift session test after the scoped graph review. [Execution order](../ROADMAP.md) · [Live checks](../README.md#roadmap).

**Waiting:** A1.2 needs a reviewed graph and Mac toolchain. W2 needs physical devices and a supported host. B2 requires B1 data evidence. iPad and Wi-Fi Aware deferred.

**Done:** P0 per-commit work logging and BLE-first control policy; fork, baseline, source map, roadmap, test protocol and handoff. Last verified upstream: `c5096ae`. No runtime claims.

Claim format: `ID | owner | branch | paths | last verified | next check | blocker`. Leave precise resume instructions on interruption.
