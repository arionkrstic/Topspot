# Topspot · delivery plan

The [homepage](README.md#roadmap) owns the live checklist. This document explains sequencing, dependencies and where to stop. The initial test pair is an iPhone 17 Pro Max and M2 MacBook Air; confirm actual hardware and OS builds before a run. iPad follows, not a prerequisite. New engineers start with the [architecture map](docs/ARCHITECTURE.md).

## 1 · Establish what we can ship — P0 → A1 and L1

Start from `baseline/passthrough`, not a moving upstream tip. Compare the [source inventory](docs/UPSTREAM.md) with the generated targets and dependency graph. Record which binaries would actually enter each app, helper and extension. Do not execute or bundle incompatible components to meet a baseline checkbox. If the complete upstream build conflicts with that rule, mark it blocked and separately identify any reduced comparison. Never label a reduced build stock.

In parallel as a workstream, not an automatic assignment, determine the permitted lifetime of the phone service. Write a capability matrix: platform/OS, target, entitlement, team type, documented use, build result, device result, limitation. Start with a small foreground Network.framework echo and CoreBluetooth sample. Check App Groups, Network Extension, widgets, Live Activity and Wi-Fi Aware separately. Keep optional targets out of the basic scheme. Record provisioning expiry and exact redacted Xcode failures. Membership is not a workaround for a prohibited use case.

**Decision:** a lawful foreground path can advance independently. A missing supported locked host blocks locked operation, even over USB. Do not build around an extension that merely keeps a proxy alive.

## 2 · First useful demo — A1 + foreground L1 → N1, T1, S1 + B1.1 → W1

**First implementation:** after the scoped dependency review, write deterministic Swift tests for BLE session startup and selection. Implement that logic, then the real BLE control path. Every Mac or iPad session, including wired use, starts with BLE discovery, peer authentication, settings synchronization and bilateral mode agreement. Do not open a proxy before agreement. Reconnect known devices securely without repeating first-time approval on every launch. Validate interruption and revocation. A simulated control exchange does not clear B1.1 hardware acceptance.

Cut a small Apple-only target. Keep proven adapters; isolate unrelated platform code rather than rewriting the tree. First show one Mac application connecting through loopback with no system route change. With Personal Hotspot off, no USB and no common access point, confirm the peer, connect, fetch a known HTTPS object and match its digest. Verify phone cellular egress independently of the local link. Turn cellular off: the transfer must stop, not move to infrastructure Wi-Fi. Disconnect and prove the prior state is intact. Repeat with the phone on infrastructure Wi-Fi and identify the actual local path. A LAN success is not a peer-link pass.

**Deliver:** route snapshots, path classification, sanitized event timeline, pass/fail by direction, and a visible reason for every refusal. Auto switching exists in source (D13) but counts as evidence only after the D1.2 replays are repeated on devices.

## 3 · Can the phone stay useful in a pocket? — W1 → W2 and P1; T1 + S1 + L1 → B1.2

Run [controlled trials](evidence/README.md) before changing reconnect logic. Separate a frozen process from a broken radio path using timestamps from both endpoints. Test whether a BLE event permits the required reconnect rather than assuming it does. Treat the black screen as a separate, explicitly unlocked product mode. It must never appear automatically after lock failure.

| Finding | Next decision |
|---|---|
| Wi-Fi works while locked but sometimes stalls | Fix the measured failing layer and rerun identical trials. |
| BLE data works, Wi-Fi does not | Continue small transfers on BLE, report constrained speed; never promise promotion until proven. |
| Only BLE control works | Keep mandatory BLE control. Report BLE forwarding blocked for this lifecycle; never discard the implementation or bypass control. |
| No supported execution while locked | Report foreground-only. Offer Pocket Mode or wired use within the tested lifecycle. No keepalive tricks. |
| Cause unknown | Keep support experimental. Gather evidence, not increasingly aggressive wakeups. |

## 4 · Keep live work alive — B1 data pass → B2; W1 + S1 → M1 → D1 and U1

Validate the session layer against simulated links first. Implement real BLE forwarding and gate its availability per tested lifecycle. Exercise each supported pair of links both ways; test abrupt loss separately from planned handoff. D1 may use only verified transports and requires BLE control even if BLE data is unavailable. U1 requires a secured manual USB path. Compare against fixed-mode controls before changing defaults. The [design contract](docs/DESIGN.md) defines thresholds and loss semantics.

**Deliver:** repeatable fake-clock and fault tests, ordered-stream proofs, bounded memory observations, expired-datagram counts, handoff interruptions and failed migration rollback.

**R1 update:** The [corrected build and test handoff](evidence/MAC-LOCAL-ETHERNET-HANDOFF.md) records offline fixed-destination TCP/UDP and ordinary Apple builds, not deployed Ethernet. The [Mac-local Ethernet decision](docs/ETHERNET-CANDIDATE.md) supersedes the earlier remote-frame design. The iPhone stays a stock socket relay. Require documented supported Mac ingress, effective signing, and Mac-local Ethernet-to-stock-SOCKS translation before requesting a physical network test. Until then, only independent sender/relay/resolver and offline boundary checks run.

## 5 · Daily use — W1 + S1 → R1; T1 + P1 + verified modes → I1; all advertised paths → Q1

Move from per-app proof to reversible Mac routing. Test privilege denial, partial install and cleanup before automatic reconnect. Keep transport selection independent from closed-lid power consent. Drive every UI surface from observed session state. Finish the security review before wider use.

**Release decision:** publish a supported-mode matrix, build and removal instructions, limitations, counters and energy data, reviewed dependencies and notices, redacted troubleshooting and rollback. No release until the BLE control, no-hotspot, trust, routing, safety and UI gates pass. A narrower foreground preview must be named as such; missing BLE or true lock remains visible. A repository is not a signed release.

## 6 · Later experiments — X1 and X2

Do not inherit hotspot-based iPad enrollment. Start with a shared Swift client that fetches one resource, then test concurrent clients. Only investigate system routing after the platform review. Evaluate Wi-Fi Aware separately; do not block the core path on it.

## Handoff after each gate

Use one small branch per claimed ID. Submit the scoped change, regression and negative tests, measured evidence or explicit reason not run, residual risk, rollback and next action. Record it as [AGENTS.md](AGENTS.md) requires. A failed gate keeps dependent functionality disabled. Device configuration, paid accounts and releases each need separate authorization.
