# Topspot · work board · 2026-12-19

**Active:**
- `A1.1 | Claude | claude/topspot-foundation-yctv24 | project.yml, Package.swift, Vendor/, scripts/, docs/UPSTREAM.md | graph recorded in docs/UPSTREAM.md (paused) | N1 target isolation on a Mac | no Swift toolchain in session; download.swift.org refused by network policy`
- `L1.1 | Claude | claude/topspot-foundation-yctv24 | docs/DESIGN.md, docs/UPSTREAM.md | capability table recorded (paused) | L1.2 foreground echo on Personal Team | no Apple SDK or devices`
- `B1.1 + D1.1 (logic only) | Claude | claude/topspot-foundation-yctv24 | Packages/TopspotCore/, .github/workflows/topspot-core.yml | 62/62 logic tests pass on Linux CI at ee6855b; gateway machine and uncompiled CoreBluetooth adapters added | TopspotCore tests workflow green on Linux, then CoreBluetooth adapters | no local Swift toolchain; CI is the compile signal`

**Next:** A1.1 trace `project.yml` through Swift products, helper copy phases and vendor binaries. L1.1 document permitted phone hosts for each lifecycle before extension work.

**Then:** N1 isolate the no-hotspot scheme. T1 add instrumentation. S1 + B1.1 implement authenticated BLE control before W1 traffic. Begin with a deterministic Swift session test after the scoped graph review. [Execution order](../ROADMAP.md) · [Live checks](../README.md#roadmap).

**Waiting:** A1.2 needs a reviewed graph and Mac toolchain. W2 needs physical devices and a supported host. B2 requires B1 data evidence. iPad and Wi-Fi Aware deferred.

**Done:** P0 per-commit work logging and BLE-first control policy; fork, baseline, source map, roadmap, test protocol and handoff. Last verified upstream: `c5096ae`. No runtime claims.

Claim format: `ID | owner | branch | paths | last verified | next check | blocker`. Leave precise resume instructions on interruption.
