# Topspot

**An iPhone cellular connection for your Mac, without Personal Hotspot.** Every session starts over Bluetooth LE. BLE always handles pairing, settings and proxy mode negotiation. Peer-to-peer Wi-Fi (target: AWDL) carries traffic by default. Auto switches to BLE data on Wi-Fi loss or sustained negligible demand, and back when needed. USB is a user-selected high-speed option, not a charging-triggered override. Topspot is a palindrome and a play on “hotspot.”

[Current work](agents/BOARD.md) · [Engineering log](agents/WORKLOG.md) · [Mandatory recording rules](AGENTS.md)

**The direct Mac build routed ordinary web traffic through an iPhone.** On a real pair, Safari completed a speed test and two independent HTTPS requests returned the expected content from the Topspot tunnel without a proxy. The phone app was in the foreground. The standard sandboxed Mac build is still relay-only.

| One foreground run | Result |
|---|---:|
| Download / upload | 265.17 / 4.44 Mbps |
| Idle latency | 41 ms |
| Latency during download / upload | 372 / 717 ms |

**Limits observed on that build:** Switching away from the iPhone app interrupted internet access. Tailscale initially worked, then lost peer reachability while public HTTPS still worked. Upload and latency under load need investigation. This is one device result, not a throughput guarantee. [Test details](evidence/FOREGROUND-ROUTING.md) · [Mac checks](docs/NATIVE-MAC-CHECK.md)

**What changed since the run:** The Mac checks routed HTTPS every minute after success, shows fewer controls up front and lets you rename paired phones under **Advanced**. The iPhone can request limited time to finish active transfers and recover on return. The Live Activity now visualizes traffic instead of listing details. Two transport bugs were reproduced and fixed in tests. Neither a faster cellular upload nor continuous background or Tailscale operation has been verified. Keep the iPhone app visible for now.

[Execution plan](ROADMAP.md) · [Architecture](docs/ARCHITECTURE.md) · [Design](docs/DESIGN.md) · [Upstream audit](docs/UPSTREAM.md) · [Test plan](evidence/README.md) · [Board](agents/BOARD.md) · [Map](agents/MAP.md) · [Contributor rules](AGENTS.md)

## Roadmap

This homepage owns status. Next means ready to claim, not underway. Gates are evidence requirements, not dates. An unsupported result closes an investigation, never a feature checkbox.

| ID | State | Outcome | What counts as done |
|---|---|---|---|
| P0 | Done | Fork and handoff | Unchanged baseline, initial source map, rules and roadmap. |
| A1 | Active | Baseline and licensing | Reproducible comparison or explicit build blockers, approved target graph. |
| L1 | Active | Supported iOS runtime | Choose a legitimate execution host before investing in lock recovery. |
| N1 | Active | Topspot-only build | No Personal Hotspot dependency with default or stale preferences. |
| T1 | Active | Measurement harness | Redacted timeline distinguishes path, process and data stalls. |
| S1 | Active | Trust boundary | Unpaired or revoked devices cannot use or resume the relay. |
| W1 | Active | First usable connection | Mac application reaches a controlled endpoint via iPhone cellular with hotspot off. |
| W2 | Active | True lock investigation | Reproduce or bound the reported outage and identify the failed layer. |
| P1 | Active | Pocket Mode | Explicit foreground fallback restores display state safely. |
| P2 | Active | Efficiency | Fewer wakeups and radio use, faster data path, smaller code; gains measured on devices before claimed. |
| B1 | Active | Bluetooth control and data trials | Prove mandatory BLE control before W1. Measure data support per lifecycle separately. |
| B2 | Active | Bluetooth forwarding | Real application bytes cross BLE with Wi-Fi and cable unavailable. |
| M1 | Active | Session continuity | A surviving phone socket keeps its ordered stream across a path change. |
| D1 | Active | Adaptive selection | Auto follows demand without flapping or silently using hotspot. |
| U1 | Active | Cable migration | Use USB by choice; test detach and explicit return to Auto. |
| R1 | Active | System routing and safety | Connect and disconnect leave no unintended network or power state. |
| I1 | Active | Native status surfaces | Every displayed state matches the data plane. |
| Q1 | Queued | Release validation | Reproducible results for each advertised device, mode and lifecycle. |
| X1 | Deferred | iPad and multiple peers | Independent feasibility first, then isolated concurrent traffic. |
| X2 | Deferred | Wi-Fi Aware research | Separate go or no-go decision, not a required dependency. |

## Implementation checklist

### P0 · Fork and handoff

- [x] **P0.1** Pin Git lineage and preserve attribution.
- [x] **P0.2** Separate upstream automation from Topspot. Publish planning and test boundaries.

### A1 · Baseline and licensing

- [ ] **A1.1** Inventory direct, transitive, binary and asset licenses; identify optional engines before any build. Isolate unapproved components.
- [ ] **A1.2** Record clean-build toolchain, schemes, unit tests, signing, stock settings and safe device comparisons. Report skipped cases, not green placeholders.

### L1 · Supported iOS runtime

- [ ] **L1.1** Map foreground, background, lock, suspension, termination, reboot and force-quit separately. Document permitted API purpose and signing per target.
- [ ] **L1.2** Prove minimal foreground echo on Personal Team first. Record entitlement failures and viable fallbacks before considering paid membership. Reject keepalive-only VPNs.

### N1 · Topspot-only build

- [ ] **N1.1** Give the fork its own app IDs, signing settings, service type, Keychain scope, defaults, names and original assets. Exclude unrelated services.
- [ ] **N1.2** Remove hotspot onboarding, discovery, auto-join, fallback and iPad triggers. Deny unsupported modes and test upgrades with persisted hotspot state. Preserve protective route exclusions.

### T1 · Measurement harness

- [ ] **T1.1** Add monotonic lifecycle, path, listener, discovery, link, ACK, queue, BLE and cellular events. Export only by consent.
- [ ] **T1.2** Create repeatable workload runner, controlled endpoint and failure fixtures. Verify timing and redaction with synthetic traffic before field runs.

### S1 · Trust boundary

- [ ] **S1.1** Pair over BLE with verified code or QR confirmation on both ends, Keychain keys, per-device revoke and encrypted links including cable. Review upstream TLS before reuse.
- [ ] **S1.2** Test denied permissions, wrong peers, stale resumes, invalid lengths and quotas. No proxy beyond loopback without an authenticated channel.

### W1 · First usable connection

- [x] **W1.2 · Isolated peer test** — Start sharing, authenticate, use phone DNS over TCP and command 5, load verified pages after idle, then disconnect cleanly. See the [device record](agents/WORKLOG.md).

- [ ] **W1.1** Use public Bonjour and peer-to-peer networking. Check actual interface, path and cellular egress for both address families; reject ambiguous paths in strict mode.
- [ ] **W1.2** Start with loopback SOCKS and a foreground phone. Test explicit Wi-Fi only, USB only when secured, Connect, Stop, cellular loss and clean disconnect.

### W2 · True lock investigation

- [ ] **W2.1** Compare screen on, background, idle lock, continuous and burst lock, power saver, infrastructure and range changes. Preserve a foreground control.
- [ ] **W2.2** Change one recovery variable per run. Record unlocked versus autonomous recovery and surviving streams. Publish a support matrix or a documented stop.

### P1 · Pocket Mode

- [ ] **P1.1** Warn that the phone remains unlocked. Use an animation-free black view, minimum brightness, temporary idle override and deliberate exit.
- [ ] **P1.2** Restore on exit, interruption and lifecycle change; test crash recovery limits, battery and thermal stops. Measure power independently of lock.

### P2 · Efficiency

- [ ] **P2.1** Remove avoidable copies and allocations on the data path (records, fragments, reassembly) and benchmark throughput with `topspot-bench` on a Mac and in Linux CI, before and after.
- [ ] **P2.2** One wake per event for the earliest deadline, idle demand sampling, one shared control ping; apply the one-timer schedulers in both apps and measure idle wakeups and energy on devices.
- [ ] **P2.3** Simplify and shrink the code without losing behaviour or protective checks; report line counts before and after.
- [ ] **P2.6** Compare benchmarks of a change and its parent in one CI job, interleaved on the same runner ([docs/EFFICIENCY.md](docs/EFFICIENCY.md#measurements)).

### B1 · Bluetooth control and data trials

- [ ] **B1.1** Implement BLE discovery, authenticated startup, settings sync and mode agreement. Test missing BLE and interruption. Begin with Mac central and phone peripheral. Compare GATT and supported L2CAP, restoration, app versus extension eligibility and IPC limits.
- [ ] **B1.2** Measure authenticated two-way payloads, latency, energy, stalls and control responsiveness under load. Test with and without Live Activity. Discovery alone fails the data gate.

### B2 · Bluetooth forwarding

- [ ] **B2.1** Negotiate frame size, respect write limits, credits and notification readiness; bound reassembly, cancellations and memory.
- [ ] **B2.2** Verify SSH, small API responses and bidirectional proxy transfers under loss, reconnect and slow readers. Disable BLE-only data mode where unsupported.

### M1 · Session continuity

- [ ] **M1.1** Extend existing mux only where needed. Authenticate session and offsets, version wire changes, bound retained data, give UDP an expiry.
- [ ] **M1.2** Inject disconnects before and after readiness. Compare exact byte counts and content in both directions. Test restart, duplicate, stale and expired state.

### D1 · Adaptive selection

- [ ] **D1.1** Implement deterministic policy with a fake clock, offered load, queue delay, hysteresis, dwell and bounded jitter.
- [ ] **D1.2** Replay low, burst and sustained workloads; assert promotion, drain, demotion, failed promotion, immediate fallback and correct offline state.

### U1 · Cable migration

- [ ] **U1.1** Require BLE agreement and authenticate before cutover. Test charging without switching, trust denial, reconnect storms, mid-transfer detach and USB-only offline behavior.
- [ ] **U1.2** Prove SSH, HTTPS and SSE continuity where sockets survive; compare route, resolver and proxy snapshots before and after.

### R1 · System routing and safety

**Do not set a persistent Wi-Fi SOCKS proxy.** Native system routing is the goal of Connect on a supported build. The current sandboxed build remains relay-only because macOS does not allow it to register this unsandboxed helper. It requires an authenticated relay, standard macOS helper approval, owned temporary routes and restoration on Disconnect. The old timed trial is historical; actual routed browsing and rollback must be checked separately. See [routing design and acceptance](docs/ROUTING.md).

- [x] **R1.1 · Foreground IPv4** — Confirm an ordinary HTTPS response, body digest and source address on the direct build’s tunnel.
- [x] **R1.1 · Regression checks** — Verify automatic routed checks, stale callbacks, protected DNS paths, batching and uploads that outlive a response in controlled tests.
- [ ] **R1.1 · Background and VPN** — [Local monitor and routing checks](evidence/RELAY-DISPLAY.md) pass. Apple builds, uninterrupted music, locked traffic and sustained private access are open.
- [ ] **R1.1** Review helper privileges; exclude discovery and relay traffic. Verify DNS, IPv4, IPv6, QUIC, captive networks, VPN conflicts and fail-closed choice.
- [ ] **R1.2** Exercise crash, sleep, wake, stale routes and user changes. Restore only owned state. Test separate closed-lid opt-in, warning, battery and thermal release.

### I1 · Native status surfaces

- [ ] **I1.1** Finish Mac menu, phone dashboard, confirmed pairing, per-mode availability and recovery reasons. Check accessibility and onboarding denials.
- [x] **I1.2 · Presentation** — Build the Live Activity and Dynamic Island views with measured traffic, reduced motion and stale states.
- [ ] **I1.2** Verify the new presentation, stale state, privacy, Stop and foreground recovery on the phone.

### Q1 · Release validation

- [ ] **Q1.1** Run matched energy and reliability trials, including eight-hour low-demand lock and separate burst testing where permitted. Publish failures too.
- [ ] **Q1.2** Review security, privacy, dependency closure, build flags, notices, signing, name availability, uninstall and rollback. No unsupported feature in release defaults.

### X1 · iPad and multiple peers

- [ ] **X1.1** Build an in-app iPad client without hotspot. Consider system-wide routing only after entitlement and purpose review.
- [ ] **X1.2** Give each client distinct identity, stream space, queues and quotas. Verify fairness, revocation, isolation and simultaneous Mac use.

### X2 · Wi-Fi Aware research

- [ ] **X2.1** Check both hardware ends, OS, region, entitlements and documented background conditions.
- [ ] **X2.2** Benchmark against the same peer Wi-Fi controls. Keep disabled unless it improves a measured limitation.

## Progress

- 2026-12-23 · R1.1 — Reviewed native refinement passed 818 package tests, 22 other portable entries and five Apple-target syntax checks. [Evidence and unsigned-build handoff](evidence/NATIVE-REFINE.md).

- 2026-12-23 · R1.1 — Do not present setup advice that conflicts with an active iPhone pairing prompt; both surfaces update at invitation expiry.

- 2026-12-23 · R1.1 — Correct the second-phone pairing instructions after independent review. Retest the corrected native candidate without hardware.

- 2026-12-23 · R1.1 — Integrate fixes for pairing guidance, stale traffic measurements, retired USB callbacks and profile smoke coverage. Independent and aggregate checks pending.

- 2026-12-23 · R1.1 — Reproduced the portable baseline: 817 package tests and 21 additional checks. Isolated refinement underway; no Apple SDK build or live route run.

- 2026-12-23 · R1.1 — Begin bounded native usability and lifecycle refinement from the verified polish branch. Portable baseline pending; Apple SDK and device gates remain open.

- 2026-12-23 · R1.1 — Reviewed and verified native polish on Linux: 817 package tests, 197 routing assertions and 21 portable entry points. [Checks and Apple handoff](evidence/NATIVE-POLISH.md).

- 2026-12-23 · R1.1 — Resolved independent review findings in Mac recovery and iPhone rate freshness; isolated confirmation and aggregate replay pending.

- 2026-12-23 · R1.1 — Integrated a native phone and Mac polish candidate with targeted regressions; independent and aggregate checks pending. [Scope and checks](evidence/NATIVE-POLISH.md).

- 2026-12-23 · R1.1 — Claimed a branch-only native app polish pass from 3e3a450; the prior portable baseline remains the last verified evidence.

- 2026-12-22 · R1.1 — Hardened PiP, Pocket Mode, background diagnostics and experimental lease cleanup; portable checks passed. [Evidence and remaining Apple checks](evidence/RELAY-DISPLAY.md#r11-follow-up--2026-12-22--offline-integration).

- 2026-12-22 · R1.1 — Isolated Standard and Direct phone plist output; portable build contracts pass.

- 2026-12-22 · R1.1 — Started separate offline follow-up for build isolation, monitor lifecycle and helper cleanup.

- 2026-12-22 · R1.1 — Prepared the background and VPN changes for six independent reviews. Portable display, link lifecycle and coexistence checks passed again. Device gates remain open.

- 2026-12-21 · R1.1 — Added a direct-only traffic PiP prototype, background byte observations and passive VPN diagnostics. 197 synthetic and loopback coexistence checks passed. Interface creation stays out of normal builds. [Results and limits](evidence/RELAY-DISPLAY.md).

- 2026-12-21 · R1.1 — Both Apple targets built unsigned. Added automatic Mac checks, local phone names, finite transfer completion, a simpler Live Activity and protected DNS checks. Fixed excess writes and a late reset during upload. [Measured behavior and outstanding checks](evidence/FOREGROUND-ROUTING.md).

- 2026-12-21 · R1.1 — Safari and ordinary IPv4 HTTPS worked on the direct build. Private peer access failed later in the same session. See [measurements](evidence/FOREGROUND-ROUTING.md).

- 2026-12-21 · R1.1 — After Start on the phone, three forced peer Wi-Fi sessions passed 16/16, 19/19 and 13/13 checks with clean teardown. Phone DNS, verified HTTPS, IPv4 and IPv6 worked. System routing stayed off.

- 2026-12-21 · R1.1 — The normal signed phone build installed and launched wirelessly. Three Mac attempts timed out during Bluetooth authentication, before peer Wi-Fi or DNS. Confirm the gateway is running before repeating the idle test.

- 2026-12-21 · R1.1 — The accepted peer link now keeps discovery alive until disconnect. Two instrumented trials passed all 16 checks each, including HTTPS after 15 idle seconds. The signed build without test switches still needs its own paired run.

- 2026-12-21 · R1.1 — Phone DNS answered over UDP and TCP on forced peer Wi-Fi. HTTPS stalled after idle with normal discovery teardown. Keeping discovery open in a test build passed the same idle check. The app change and longer tests are pending.

- 2026-12-21 · R1.1 — Redirected DNS now asks iOS for records on cellular instead of sending packets to the Wi-Fi router. Mac controls passed, including a restart with a query pending; [phone DNS and sustained peer traffic](docs/ROUTING.md) still need a paired run.

- 2026-12-21 · R1.1 — The phone rejected an unavailable peer path during a stall. A separate cellular-scoped system query worked while raw DNS to the default resolver timed out.

- 2026-12-20 · R1.1 — The peer connection reset before the Mac closed it. A separate Bluetooth-only trial reproduced the phone DNS timeout.

- 2026-12-20 · R1.1 — Installed the signed Mac update. In an isolated peer session, DNS over both public address families led to verified HTTPS pages. A phone-resolver timeout and later stalls still block normal use.

- 2026-12-20 · R1.1 — On an IPv6-only cellular path, a numeric IPv4 connection succeeded twice with the concrete cellular interface and timed out twice with the type alone. Checking the full relay next.

- 2026-12-20 · R1.1 — Investigating numeric IPv4 stalls on the cellular path separately from Mac VPN changes during a session.

- 2026-12-20 · R1.1 — Signed, installed and launched the direct Mac build from 70689c4. All ten local Mac test groups passed. On the previous build, IPv4 connections stalled even without a DNS lookup. System-wide browsing remains unverified.

- 2026-12-20 · R1.1 — Unsigned Mac, simulator and device SDK checks passed. The build host disconnected during signing. Installation and system-wide DNS are unverified.
- 2026-12-20 · W1.2 — All 809 portable tests passed at 70689c4, including the peer marker export regression.

- 2026-12-20 · W1.2 — Changed the fixed peer failure tags to pass existing report screening and added an export regression. No change to the privacy filter.

- 2026-12-20 · R1.1 — Added an [opt-in IPv6 resolver](docs/ROUTING.md) to the direct Mac build. VPN DNS takes precedence. Testing the signed helper and application separately from system routing.

- 2026-12-20 · R1.1 — Started integrating the isolated IPv6 DNS path as an explicit Mac choice. Keep VPN DNS ownership and the existing phone default.

- 2026-12-20 · R1.1 — Physical peer relay: native verifier passed repeated address and authority queries via an isolated IPv6 resolver test. Default VPN DNS and peer stalls remain open. No system routing exercised.

- 2026-12-20 · R1.1 — Extended bounded VPN DNS retries and separated VPN and phone DNS errors. Eight loopback cases passed. Ordinary browsing remains blocked pending a device retest.
- 2026-12-20 · W1.2 — Added session-name resolution after silent browsing. Peer link observed on hardware; dial markers now survive trace filtering. Internet traffic remains unverified.

- 2026-12-20 · R1.1 — Permit a scoped original multicast or limited-broadcast link with a unique new direct owner; retain exact VPN unicast checks. Device confirmation pending.

- 2026-12-20 · R1.1 — Reproduce a protected-route mismatch when a Mac leaves infrastructure Wi-Fi before starting the direct relay.

- 2026-12-20 · R1.1 — Retry DNS startup on the selected resolver; recheck routes and forwarding before success.

- 2026-12-20 · R1.1 — Investigate selected-resolver readiness on restored routing at a445a34.

- 2026-12-20 · R1.1 — Integrated and tested the original routing engine and both Apple build profiles. [Read the restore report and shortest attended test](evidence/PASSTHROUGH-RESTORE-HANDOFF.md); real system DNS, HTTPS and phone egress remain open.

- 2026-12-20 · R1.1 — Report the actual DNS/coexistence, staging, child or interface failure without exposing commands or paths; refreshed the app removal fixture.
- 2026-12-20 · R1.1 — Required both original-child election and a response from the selected resolver before returning a successful start; fixed the handoff fixture’s Mac deployment target.
- 2026-12-20 · R1.1 — Connected both generated Mac helper targets to the single-sourced restored engine. The direct product enables native Connect; standard sandboxed builds remain relay-only.
- 2026-12-20 · R1.1 — Added a separate direct-distribution Xcode project. Verified the generated entitlement path is different from the sandboxed build; no registration or installation was performed.
- 2026-12-20 · R1.1 — Began the Passthrough restoration from main. The upstream engine exists at the baseline digest, but the Mac target still dispatches the custom tunnel at this checkpoint.

- 2026-12-20 · R1.1 — Reject unexpected staging files and directories instead of removing them during a helper launch.

- 2026-12-20 · R1.1 — Compare original and candidate DNS over real local SOCKS and add a bounded, opt-in [resolver diagnostic](evidence/PASSTHROUGH-RESTORE-DNS.md). Physical DNS remains unverified.
- 2026-12-20 · R1.1 — Start an isolated comparison of Passthrough and Topspot DNS framing and resolver policy.

- 2026-12-20 · R1.1 — Reuse original utun/Hev engine; verify real unprivileged Hev child startup twice without changing system networking.
- 2026-12-20 · R1.1 — Trace the original Passthrough engine before restoring its isolated helper target.

- 2026-12-20 · W1.2 — Invalidate connectivity proof when the mux changes links, retain a verified route owner during a bounded handoff, and distinguish DNS configuration from observed DNS success. [Local transport checks](evidence/RESTORE-PASSTHROUGH-TRANSPORT.md).
- 2026-12-20 · W1.2 — Checking SOCKS compatibility and whether completed link changes invalidate the previous route proof.

- 2026-12-20 · W1.1 — The attended system probe now refuses active PAC, scoped proxies and policy changes; the helper checker also rejects the old engine’s linked symbols.
- 2026-12-20 · W1.1 — Added [direct system acceptance](evidence/RESTORE-SYSTEM-ACCEPTANCE.md); 19 offline checks distinguish ordinary routed traffic from a SOCKS-only transfer.
- 2026-12-20 · W1.1 — Claimed an independent Passthrough restore comparison: preserved source alone is not active routing.

- 2026-12-20 · R1.1 — Tested the versioned direct-helper boundary and bounded shutdown offline; signed service activation remains unverified.
- 2026-12-20 · R1.1 — Claimed Passthrough helper ownership, signed-host gating and offline recovery checks.

- 2026-12-20 · W1.2 — Add backward-compatible peer-loss signaling and exact-byte handoff regressions.

- 2026-12-20 · R1.1 — Integrate the native engine, narrow helper, coexistence policy, Connect lifecycle and truthful status as a compile-only candidate.

- 2026-12-20 · W1.2 — Reject a replacement link at its actual setup deadline while preserving the working path.

- 2026-12-20 · N1.1 — Add an unsigned native routing build profile with matching helper and Mac compiler checks.

- 2026-12-20 · N1.1 — Match checked-in app and widget metadata to XcodeGen and restore the iPhone session URL scheme.

- 2026-12-20 · R1.1 — Start native routing integration from the latest already-published relay fixes.

- 2026-12-20 · Q1.6 — Clarify the exact-revision unsigned build and attended W1 test handoff.

- 2026-12-20 · B2.1 — Show an unmeasured Mac relay rate at startup and after a sampler gap, rather than stale throughput or zero.

- 2026-12-20 · T1.1 — Attribute iPhone control recovery only to the retained client and count trace entries without copying the ring.

- 2026-12-20 · Q1.6 — Distinguish unsupported Bluetooth hardware from a powered-off radio in the Mac status label.

- 2026-12-20 · I1.2 — Drop queued Live Activity observations from retired gateway generations.

- 2026-12-20 · W1.2 — Avoid redundant peer discovery timer submissions while preserving eligibility and setup deadlines.

- 2026-12-20 · B2.1 — Restart Auto demand windows when the sampler loses continuity.

- 2026-12-20 · N1.1 — Make the packaging fixtures independent of the caller’s Xcode configuration.

- 2026-12-20 · W1.1 — Close both relay directions when the final write fails.

- 2026-12-20 · N1.1 — Reject global Xcode overrides before any smoke build and report malformed product plists per target.

- 2026-12-20 · Q1.6 — Opened a second review of the overnight relay, gateway, transport, build, routing and Activity changes.

- 2026-12-19 · W1.1 — Verify the actual SOCKS CONNECT parser and byte pumps against one owned loopback origin.

- 2026-12-19 · W1.1 — Join a real local client, production Mac relay and the real gateway method parser in one repeatable check.

- 2026-12-19 · W1.1 — Exercise the real SOCKS method negotiation through an interrupted partial greeting.

- 2026-12-19 · N1.1 — Make the generic iPhoneOS SDK a selectable unsigned build gate with separate output.

- 2026-12-19 · W1.1 — Separate local allocation, idle and method negotiation deadlines.

- 2026-12-19 · B2.1 — Reset spent promotion budget only when a genuinely new user session starts.

- 2026-12-19 · I1.2 — Show selected versus active transport and verify the actual refresh registry.

- 2026-12-19 · W1.1 — Run the inherited SOCKS greeting parser over the production gateway mux fixture.

- 2026-12-19 · I1.2 — Make gateway lifetime totals explicit and consolidate portable presentation checks.

- 2026-12-19 · B2.1 — Drop prior control generation latency on loss without dropping local demand counters.

- 2026-12-19 · I1.1 — Keep existing streams during authenticated recovery grace but refuse new OPEN until current control proof returns.

- 2026-12-19 · B2.1 — Verify actual mux and resume bridge with repeated candidate failure and transport replacement.

- 2026-12-19 · I1.1 — Exercise a real in-process gateway mux through fragmented open, suspension and resume.

- 2026-12-19 · W1.1 — Constrain the Mac proxy fixture to one owned loopback origin and cover exhausted greeting slots.

- 2026-12-19 · I1.2 — Publish only measured current-link rates and refuse a skipped ActivityKit refresh receipt.

- 2026-12-19 · N1.1 — Reject a bundled helper requiring a newer OS than Topspot supports.

- 2026-12-19 · N1.1 — Fail the unsigned Mac smoke if resolved app or helper compiler settings enable the trial.

- 2026-12-19 · W1.1 — Align the first attended relay procedure with distinct relay and Internet states.

- 2026-12-19 · I1.2 — Keep the original relay mark readable across compact and minimal widths.

- 2026-12-19 · W1.2 — Retain bounded retry history across peer discovery withdrawal and reappearance.

- 2026-12-19 · I1.1 — Record resume only after a live gateway mux accepts the work on its own queue.

- 2026-12-19 · W1.1 — Reject an OPEN at registration when its mux lost transport, and retire local record streams once.

- 2026-12-19 · N1.1 — Require the expected inert helper payload and session URL metadata in Apple product checks.

- 2026-12-19 · W1.1 — Ignore queued reads from the retired mux transport and correlate controlled proxy phases without persistent logs.

- 2026-12-19 · I1.2 — Add a read-only Live Activity refresh, scoped session links and consistent truthful status.

- 2026-12-19 · I1.1 — Require proof before labeling replacement Bluetooth control authenticated.

- 2026-12-19 · R1.1 — Do not report routing off when helper cleanup is unverified.

- 2026-12-19 · W1.2 — Reject expired incoming link readiness before adopting the socket.

- 2026-12-19 · I1.1 — Retire terminal gateway mux generations and report capabilities only on authenticated control.

- 2026-12-19 · W1.1 — Exercise real loopback admission at the SOCKS greeting deadline.

- 2026-12-19 · W1.1 — Refuse fresh clients on suspended mux and bound unfinished SOCKS method negotiation.

- 2026-12-19 · B2.1 — Rate-limit repeated idle demotion attempts that fail after acceptance.

- 2026-12-19 · W1.2 — Reject late peer readiness against the current candidate and setup deadlines.

- 2026-12-19 · R1.1 — Require fresh relay proof before helper registration and enforce a shared hard trial ceiling; default stays off.

- 2026-12-19 · I1.1 — Reject callbacks from retired gateway links and deduplicate repeated lifecycle events.

- 2026-12-19 · W1.2 — Retry a fresh socket for unknown candidate paths and end dead discovery without discarding a healthy in-flight dial.

- 2026-12-19 · R1.1 — Start isolated overnight relay, recovery, and activity verification; routing stays disabled.

- 2026-12-19 · R1.1 — Add a gated Mac routing trial and relay-only status; leave registration and activation disabled.

- 2026-12-19 · R1.1 — Start an off-by-default Mac routing helper; no Wi-Fi proxy writes.

- 2026-12-19 · B2.1 — Close a peer Wi-Fi connection when its active route becomes unacceptable, without flushing held records onto that route.

- 2026-12-19 · Q1.2 — Strict cellular forwarding no longer consults the inherited diagnostic interface override.

- 2026-12-19 · I1.1 — The iPhone persists pairing attempt state before offering a code and discards a removed peer’s in-flight confirmation.

- 2026-12-19 · W1.1 — Canceled Mac discovery no longer reconnects late; removal stops local access even if secure storage is unavailable.

- 2026-12-19 · I1.1 — Aligned phone status with confirmed cellular availability and blocked sharing when the device identity cannot be loaded safely.

- 2026-12-19 · W1.1 — Preserved current Bluetooth availability and selected mode after pairing; blocked startup on unavailable persistent identity.

- 2026-12-19 · N1.1 — Compiled against macOS, iOS Simulator and generic iPhone SDKs; verified app and widget packaging and included dependency notices.

- 2026-12-19 · Q1.2 — Removed the lone tracked Python bytecode file and ignored generated Python caches.

- 2026-12-19 · D1.11 — Recorded simulated one-sided BLE retire failures and the foreground test gate; wire behavior remains unchanged.

- 2026-12-19 · Q1.2 — Documented separate evidence for an active peer socket and carrier egress during the same W1 transfer.

- 2026-12-19 · B2.1 — Added a two-pump regression for a final one-byte write after a transport switch and partial credit return.

- 2026-12-19 · D1.11 — Verified that late old-generation close and status callbacks do not disrupt a newly reconnected session.

- 2026-12-19 · I1.1 — Pocket Mode now checks safety before entering and restores the prior state; expired Live Activity readouts say Stale.

- 2026-12-19 · W1.1 — Both Apple schemes build unsigned; the Mac now reports an unavailable loopback proxy and offers an explicit retry.

- 2026-12-19 · B2.1 — Stopped treating the first available interface as proof of peer Wi-Fi.

- 2026-12-19 · B2.1 — Fixed a BLE pump stall when draining control traffic makes room for a deferred grant.

- 2026-12-19 · D1.11 — The Mac no longer reports Internet before receiving positive authenticated cellular status.

- 2026-12-19 · N1.1 — The inherited TopspotMac app builds unsigned on Xcode 27.2; added a repeatable Apple smoke runner.

- 2026-12-19 · Q1.2 — Added a proxy-only W1 transfer check with loopback fixtures; no Apple or cellular trial is claimed.

- 2026-12-19 · N1.1 — Continued from the verified foundation branch and prioritized the first unsigned Apple builds and foreground relay demo. Apple and device gates remain open.

- 2026-12-19 · P2 — CI passed with 740 tests on round 27. The new end-to-end Bluetooth data rows show where the time goes: the encrypted "send more" permission each device returns after every piece it reads takes about 40% of the time for small sends, and a send just over a message size pays about 24% for its small leftover piece. Reducing those permission messages is the next step.

- 2026-12-19 · P2 — Added a speed test that times encrypted Bluetooth data from one device to the other through every step, plus tests that every message arrives intact and in order; it should show whether the encrypted "send more" permission each device returns after every piece it reads is the largest remaining cost. The Bluetooth message code lost 58 leftover lines from the speed work. Not yet compiled; CI and the benchmark next.

- 2026-12-19 · P2 — CI passed with 736 tests on round 26, first time. The same-runner benchmark confirmed the Bluetooth sender is 32 to 55% faster on its own and the whole Bluetooth send-and-receive path 15 to 27% faster again. Over rounds 18 to 26 the Bluetooth data path went from about 18 to 165 MB/s at the smallest packet size on the CI machine.

- 2026-12-19 · P2 — The Bluetooth sender does less bookkeeping for each small piece it hands to the radio (no duplicate copies, no re-reading of headers, no needless queue shuffling), with the same bytes sent; new tests compare it step by step with a simple reference. Two sets of Bluetooth tests now share one reference copy of the message splitter and joiner, so test code is about 100 lines shorter with the same 733 tests. Not yet compiled; CI and the benchmark next.

- 2026-12-19 · P2 — CI passed with 733 tests on round 25, first time. The same-runner benchmark confirmed another large Bluetooth gain: putting received packets back together is about twice as fast, and the whole Bluetooth send-and-receive path is 43 to 66% faster on top of the previous round's doubling. The tests now run 99.1% of the shared code's lines.

- 2026-12-19 · S1 — Added 34 tests for pairing, retry timing and session-control paths the tests were not running yet, and fixed three cases where a broken clock reading or a bad random number could leave pairing open forever, keep a pairing prompt from ever timing out, or stall reconnection; they now refuse safely. Bluetooth reassembly of received packets does less work per packet, and the trial-report tool and network-change record are 138 lines shorter with identical output. Not yet compiled; CI and the benchmark next.

- 2026-12-19 · P2 — CI passed with 692 tests on round 24, first time. The same-runner benchmark confirmed the largest gain so far: the Bluetooth data path now moves 2.1 to 2.6 times as much data for the same processor time, and splitting messages into Bluetooth packets is up to 10 times as fast. Less processor time per Bluetooth packet means less battery used on both devices whenever Bluetooth carries data.

- 2026-12-19 · P2 — CI passed with 686 tests on round 23, and the first coverage report shows the tests run 98.2% of the shared code's lines (5,805 of 5,910), lowest in the pairing flow at 91%. Round 24: Bluetooth now builds each message in one piece of memory instead of one per packet and copies received packets straight into place, with identical bytes on the air; the security code is 103 lines shorter with the same behaviour; and the speed and security notes are about a quarter shorter, with every result kept. Not yet compiled; CI and the benchmark next.

- 2026-12-19 · S1 — Checked every part of the code that reads data from the other device or from storage, so damaged or hostile data is refused instead of crashing; found and fixed one case (a saved routing record at its largest possible number) and added 23 automated checks. The automatic test run now also reports how much of the shared code the tests exercise, file by file, worst first; it only reports and never blocks. Not yet compiled; CI next.

- 2026-12-19 · S1 — CI passed with 663 tests on round 22, first time, with no speed change. The work board's next steps now list the first Mac build, the device checks owed and the one open design decision (R10).

- 2026-12-19 · S1 — If the Mac reconnects over Bluetooth before the iPhone notices the old connection ended, the iPhone's Bluetooth layer now starts the new connection clean instead of carrying leftovers that could break it. A suspected ordering problem between sending and receiving was traced and cannot happen. The counter-limit security check (gap 5) is now recorded as tested. Core test code is 58 lines shorter with all 466 core tests kept. Not yet compiled; CI next.

- 2026-12-19 · S1 — CI passed with 663 tests on round 21, first time, including the new stress test of the decryption code (it runs in a third of a second). The speed comparison shows no change, as expected.

- 2026-12-19 · S1 — Reviewed the sped-up code that decrypts incoming data line by line and added a stress test that throws damaged, cut, repeated and reordered data at it, checked against a simple reference reader; it found and fixed one small bug where a Bluetooth link could announce "ready" twice. If the Mac's Bluetooth link quietly reconnects, the iPhone app now treats it like a real disconnect and stops Bluetooth data and any pairing at once. The connection-handling code is 59 lines shorter with the same behaviour. Not yet compiled; CI next.

- 2026-12-19 · S1 — CI passed with 650 tests on round 20, including the 8 new reconnect-grace tests. The speed comparison confirmed no change, as expected for a round that touched no data code.

- 2026-12-19 · P2 — Two long plans for app changes already made were cut to short records (about 45 KB down to 11 KB), the first-build risk list lost a fifth with every open item kept, the iPhone app lost a few unused pieces, and the Mac now wakes less precisely while it only waits for you to reconnect, saving a little power. Not built on Apple hardware.

- 2026-12-19 · S1 — If the Mac's Bluetooth control link reconnected before the iPhone noticed it had dropped, the iPhone could keep passing data unchecked for about 40 seconds instead of the allowed 30, or longer during pairing. It now starts the 30-second limit at once (D31, security gap 12). Another Mac still cannot take over the connection. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 642 tests, including the new Mac-and-iPhone soak test. The benchmark comparison with fixed memory settings is now steady: on a change that touched only tests, every speed case stayed within 3.6% and most within 1%, where large-message cases used to swing by 30 to 60%. The soak also showed Bluetooth data paths disagreeing between the two devices for up to 36 seconds, which is the open design question R10.

- 2026-12-19 · P2 — The round 19 CI build stopped on one compile error in a new test file; it is fixed and the tests are rerunning.

- 2026-12-19 · D1 — A new simulated test runs the Mac and iPhone logic against each other with dropped messages, failures and user actions. Building it found and fixed two cases where a connection could stay open after it should have closed: after a Disconnect or mode change whose message could not be sent, and when the iPhone dropped a pending switch onto the path it was already using. It also found an open design question: when one device closes its Bluetooth data path, the other is not told (docs/BUILD-RISKS.md R10). Four more copying slowdowns were removed, and the benchmark now runs both versions with fixed memory settings so large-message results stop jumping. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 625 tests on round 18. Building Bluetooth fragment headers in one step made the Bluetooth data path 26 to 43% faster on the same runner. The new copy-method rows show the method blamed for the round 17 slowdown is as fast as the others, so large-record swings are memory-layout noise between runs; making that measurement steadier is next.

- 2026-12-19 · D1 — The iPhone app now handles each event fully before starting the next, through the tested driver, so a dropped Mac can no longer keep a session open past its 30-second grace. Not yet built or tried on a device.

- 2026-12-19 · P2 — Reverting the tiny sealing change made large-record speed steady again (CI passed, 625 tests). A check of which ways of copying data are fast found the reverted method was not itself slow, so new benchmark rows now time each copy method directly. Bluetooth fragment headers and small control messages are now built in one step instead of byte by byte, and the security tests are 275 lines shorter with every test kept. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 625 tests on round 17. The benchmark showed large encrypted records slowing by about a third, and swinging widely between runs, after a tiny change to how sealed data is copied, so that change is reverted; it was only ever worth a few billionths of a second per record. The new tests that pin the exact encrypted bytes stay.

- 2026-12-19 · Q1 — Fixed six Mac problems found in review, none tried on a device yet: pairing now gives up after about two minutes and can be cancelled, and it no longer stops at an iPhone that isn't pairing; Disconnect gives the iPhone up to a second to hear goodbye; after the iPhone restarts its side, web traffic resumes within about 10 seconds instead of two minutes; a stale USB message no longer sticks in the menu; switching iPhones no longer wastes a reconnect attempt. One peer Wi-Fi energy question still needs devices.

- 2026-12-19 · D1 — The iPhone side now has a tested way to handle each step fully before starting the next (the Mac got this last round), so a late timer can no longer keep a dropped Mac's session open past its 30-second limit; the iPhone app switches over next round. Encryption of outgoing data was checked: almost all remaining cost is inside the encryption library, and one tiny saving was made with identical bytes. 28 new tests. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 597 tests on round 16, first time. The same-runner benchmark shows every encrypted-data case faster and nothing slower: a 64 KB transfer read in one piece is 77% faster, read in network-sized pieces 124% faster, and small records about 20% faster. Over the last two rounds, encrypted data read in network-sized pieces has gone from about 290 to 630 MB/s on the CI machine.

- 2026-12-19 · B2 — Both apps now send and receive Bluetooth data through the shared, tested building block, so the bug that resent old data cannot come back, and about 80 lines of app code are gone. Not yet built for Mac or iPhone.

- 2026-12-19 · D1 — The Mac now finishes handling one connection event before starting the next, so a sudden link loss can no longer leave it acting on old information. When the Mac has given up on a missing iPhone, it checks its traffic every 30 seconds instead of every 4 until you press Connect (about 120 wakeups an hour instead of 900). Receiving a large encrypted message in one piece now uses the same reused workspace as the split path. Not yet compiled; CI and the benchmark comparison next.

- 2026-12-19 · P2 — CI passed with 578 tests on round 15, first time. The same-runner benchmark confirmed the biggest gain so far: encrypted data read in network-sized pieces is 56% faster, and large transfers read in 16 KiB pieces 24% faster, with nothing slower.

- 2026-12-19 · Q1 — A careful read of the Mac and iPhone app code found and fixed eight mistakes no automatic test could catch: one could crash the app when Bluetooth failed, some could leave a connection stuck or quietly using power, and one kept the iPhone advertising over Bluetooth after an unused pairing window ended. Nine less certain issues are listed for device trials in docs/BUILD-RISKS.md. Not built yet.

- 2026-12-19 · S1 — The iPhone now stays locked against pairing guesses even if its saved record of failed attempts holds impossible times; two such cases used to unlock it early, and 11 new tests pin every kind of damaged record. Found why last round's small-read speed-up did nothing (a buffer meant to be kept was being freed for every message) and fixed it. Added one shared, tested building block for Bluetooth data so a message can never be sent twice, to be switched on in the apps next round. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 539 tests on round 14, first time. The same-runner benchmark confirmed the receive-path change: a 256 KiB stream read in 16 KiB pieces is 11% faster in every paired run. Reads in small 1448-byte pieces did not change, and nothing got slower.

- 2026-12-19 · B2 — Fixed a bug in both apps that would have broken the encrypted Bluetooth data link after its second message: each send kept a copy of what it had already sent and would have sent it again. Bluetooth data also no longer copies a partly received record on every read. Found while applying a receive-path note; not yet built.

- 2026-12-19 · P2 — When encrypted data arrives in small pieces, the receiving side now copies each piece once and stops reserving and releasing large memory blocks for every split record, with six new tests that compare it piece by piece against a simple reference reader. A sweep for unused code found the code already lean and removed four small leftovers. The notes on code shrinking are now a fifth of their old length. Not yet compiled; CI and the benchmark comparison next.

- 2026-12-19 · P2 — CI passed with 533 tests on round 13, first time, including the 10 new idle-traffic tests whose counts were worked out by hand. The same-runner benchmark shows no change beyond 10%, as expected for a round with no data-path changes.

- 2026-12-19 · Q1 — Project documents trimmed by about a tenth (22 KB), with outdated status notes and repeated text removed and the architecture overview and file map brought up to date; no decision, number, procedure or privacy promise was dropped. A hand read of all the Apple-only app code found nothing certain to fail; the 16 places that might need a small fix at the first Mac build, and how to run it, are in docs/BUILD-RISKS.md. Nothing built yet.

- 2026-12-19 · P2 — Measured what an idle connection sends over Bluetooth in an hour: with normal settings nothing after setup, and a new test fails if that ever changes (D30). In the optional heartbeat trial mode the Mac checks the link half as often while idle (360 instead of 720 times an hour at 5 s) and still notices a dead link as quickly. The diagnostic trace no longer reshuffles its whole history on every event once full, and the trial report adds up results in one pass. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 523 tests on round 12, first time. The same-runner benchmark found no speed change beyond 10% in either direction, so the shorter code costs nothing in speed; small messages were up to 7% faster.

- 2026-12-19 · P2 — The Mac no longer says "Paired." when it could not save the pairing; it now says nothing was paired, like the iPhone. The iPhone's speed display can no longer crash on an impossible reading. Peer Wi-Fi and USB reads now wait for a whole record and small writes are combined while one is in flight, so the devices should wake and copy less with the same bytes in the same order; the Bluetooth adapter code is about 100 lines shorter. Not built or tried on a device yet.

- 2026-12-19 · P2 — Shared connection logic is about 140 lines shorter, and messages between the Mac and iPhone are packed and unpacked without building new helpers each time. Test code is about 200 lines shorter with all tests kept, and 12 new tests pin the exact encrypted bytes, checked against an independent reference, so later speed work cannot change what goes over the link unnoticed. The first same-runner benchmark comparison worked: on a commit with no code change every case stayed within about 6%. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed with 511 tests on the connection deadline, test consolidation and app pass. The first A/B benchmark stopped before running because git refused the checkout's ownership inside the CI container; the step now marks the checkout as safe.

- 2026-12-19 · P2 — App code shrank from 3670 to 3566 lines with behaviour kept, and the Mac's demand sample reads the Bluetooth counters once instead of twice. CI now benchmarks each new commit against the previous one on the same runner, alternating runs, so the roughly 30% difference between runners no longer hides or fakes a gain (P2.6). The four efficiency documents are merged into docs/EFFICIENCY.md, and the old files point to it. Not compiled; the comparison runs for the first time on this push.

- 2026-12-19 · D1 — A Bluetooth connection attempt that finds no iPhone within 30 s now stops (the scan ends) and counts against the bounded recovery budget, so a Mac whose iPhone is gone goes offline instead of scanning until Disconnect; Connect restarts a session that gave up (D29). SessionMachine and BLEFlow shrank (−22 and −15 lines) and shared test fixtures cut 61 test lines with all 503 tests kept, plus new deadline and soak tests. Not yet compiled; CI next.

- 2026-12-19 · P2 — CI passed on the crypto and trace pass (503 tests). Benchmark: encrypted streams read in small pieces got about 50% faster, beyond the roughly 30% that this run's faster runner added to code that did not change; the other gains are within that runner variance. Recorded both runs side by side in docs/PERFORMANCE.md.

- 2026-12-19 · P2 — Cut radio and screen work in source (not yet compiled): the Mac scans only until a connection starts (it could keep scanning after Disconnect before), the iPhone stops advertising while its Mac is connected and asks for power-saving Bluetooth latency when Bluetooth only carries control, both apps redraw only on real changes, the iPhone samples every 30 seconds with no Mac connected, and the pairing lockout redraws once a minute instead of every second. Savings are computed, not measured.

- 2026-12-19 · P2 — Second compression pass on the trace, report and pairing code (3,949 to 3,744 lines, identical output) and a closer look at where a sealed record's time goes: most of the fixed cost per record sits inside the crypto library, so I trimmed the copies Topspot controls, made a partly received record reserve its full size once, and added seal and open rows to the benchmark. CI result and new numbers in the next record.

- 2026-12-19 · P2 — Simplified both apps: the code the Mac and iPhone controllers shared (link streams, the Bluetooth backlog, the wake timer and a few constants) now lives once in Topspot/Shared, and the Bluetooth backlog keeps a running byte count instead of re-adding its queue on every sample. Behaviour is meant to be unchanged; not compiled.

- 2026-12-19 · P2 — Simplified the Bluetooth and network link code: the Mac and iPhone Bluetooth adapters now share one copy of the flow logic (BLELinkCore), and the two data-link listeners and the dialer share one pending-handshake helper. The old unauthenticated USB connection path, which nothing used, is removed, and the iPhone's dialer now stops Wi-Fi browsing as soon as it can dial nothing more. Not compiled on Apple yet; CI result in the next record.

- 2026-12-19 · P2 — First throughput numbers from CI (Linux runner, release build): sealed records at 155 MB/s for 1 KiB and 748 MB/s for 16 KiB, the encrypted stream at 240-390 MB/s, and Bluetooth fragmentation well beyond any real radio rate. Simplified the session and gateway state machines (3,683 to 3,585 lines) by merging three copies of the fallback logic and four of the client teardown. Behaviour is unchanged; CI result in the next record.

- 2026-12-19 · P2 — All round-8 optimisation code compiled on the first CI run: 503 tests, 0 failures, and the new benchmark tool builds. CI now also runs the benchmark in release mode after the tests, so throughput is recorded on every change.

- 2026-12-19 · N1 — Wired the round-7 and power changes into both apps (not yet compiled): control messages are sealed only when there is room, stale Bluetooth data is dropped at a data-session boundary, the iPhone keeps a link open during pairing, both apps trace Bluetooth counters, credit mode and the accepted network path, each app keeps one timer for its session deadlines, and demand is read every 4 seconds while idle.

- 2026-12-19 · P2 — Both session machines now ask for one wake at a time, for their earliest deadline, and each device can read demand every 4 seconds instead of every second while idle; a burst still promotes within 3 seconds plus 4, demotion stays on time, and the heartbeat no longer pings when a latency probe has just answered. Wake counts are worked out from the logic, not measured. Written by a parallel worker; CI result in the next record; app changes follow.

- 2026-12-19 · P2 — Made the data path faster in logic: removed three places where cost grew with the square of message size (Bluetooth reassembly, stream receive buffering and record decoding), replaced an O(n) queue pop with O(1), and sealed and opened records without intermediate copies, with wire formats and every check unchanged. Added topspot-bench to measure throughput; no numbers yet. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · Q1 — Simplified the trace, recovery, transport and pairing code: those sources went from 5,136 to 5,006 lines with formats and behaviour unchanged, plus a new test pinning which transports each mode allows. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · S1 — The iPhone's inherited SOCKS server now keeps sites, addresses, ports and DNS servers out of every log line in Topspot, and never sends a local DNS lookup to a public resolver (it refuses cleanly if the iPhone has no DNS server). Passthrough's defaults are unchanged. Also fixed a crash in waiting: neither Topspot app set the PassthroughID key that inherited code needs at startup. Not compiled yet.

- 2026-12-19 · B2 — The Bluetooth adapters can now check for room before sealing a control message, so a full queue no longer wastes an encryption nonce; they can drop stale data at a data-session boundary with consistent credit; and the Mac no longer reports a link loss twice or lets a late callback from an old link disturb a new one. The traces can record Bluetooth data counters, how credit was sent and which network path a link was accepted on, and topspot-trace reports them. Procedures with provisional pass numbers now exist for the Bluetooth throughput trial and the security device checks. Written by parallel workers; CI result in the next record.

- 2026-12-19 · D1 — Neither device now waits on the other over Bluetooth control without a bound: a control link must authenticate within 10 seconds (the iPhone pauses this during pairing), and a proposal must be answered within 10 seconds or it is handled like a rejection, with backoff in Auto. Written by a parallel worker with soak faults for silent handshakes and lost decisions; CI result in the next record.

- 2026-12-19 · D1 — CI on the setup-deadline change ran 432 tests with 1 failure: a security test expected the gateway's acceptance without its new deadline wake. Updated that expectation; no production change.

- 2026-12-19 · Q1 — Added fill-in result sheets for every planned device trial (first build, W1, each W2 run, LT1-LT7, USB, security device checks, Bluetooth throughput) and a How to file evidence section with one file-name rule and redaction steps. Templates only; several procedures still lack clear pass criteria (Bluetooth throughput, the security device checks and some USB and first-build steps).

- 2026-12-19 · N1 — Fixed problems a review found in both apps (not yet compiled). Mac: a Remove… button with confirmation for each paired iPhone, a note on what Copy diagnostics contains, skipping a nearby stranger's Topspot iPhone that fails authentication, preferring the iPhone that last authenticated, treating an unqueued encrypted message as lost control, and the listener-reuse trial variant. iPhone: Bluetooth data closes with its Bluetooth connection, an unqueued encrypted message ends the session, the pairing screen counts down a lockout, the Live Activity ends when its Mac is removed and stays current while idle, Stop lets its goodbye go out, and pairing steps time out.

- 2026-12-19 · D1 — Every data path now has a setup deadline on both devices (peer Wi-Fi and USB 20 seconds, Bluetooth 15): a path the iPhone armed but never bound is cleared through the normal fallback or bounded retry instead of waiting forever. Bluetooth credit now starts locked until authentication by default, and the peer Wi-Fi listener can be reused for the listener trial variant. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · Q1 — Checked the Topspot documents against the source and fixed stale statements, added a one-page architecture map (docs/ARCHITECTURE.md), and drafted Topspot's own privacy policy and a short user help page for the maintainer to review. The privacy review flagged two inherited behaviours to decide on: the iPhone's SOCKS server writes destinations to the system log (private in release builds), and DNS falls back to a public resolver when the iPhone has none. Documentation only.

- 2026-12-19 · W2 — Added the switches the locked-screen trials need, read from a debug-only setting that defaults to today's behaviour: a sealed Bluetooth control heartbeat that declares control lost after a bounded silence, reconnection triggered by Bluetooth, and reconnecting to the last known iPhone before scanning. Each trace records which variant ran. Listener reuse is not wired yet and the warm-session variant is refused as not built. Logic written by a parallel worker; CI result in the next record. Apple code not yet compiled.

- 2026-12-19 · B2 — Bluetooth flow-control credit now travels inside the encrypted control session: no data credit before authentication, sealed grants once both ends support them, and plaintext grants refused after that, with plaintext kept only for older peers. Unencrypted fragment framing can at worst fail or stall a link. Written by a parallel worker and wired into both apps; CI result in the next record. Apple code not yet compiled.

- 2026-12-19 · N1 — Completed the Xcode project spec, permission wording, Mac sandbox entitlements and privacy manifests for the Mac app, iPhone app and widget, with an App Store readiness page (docs/APPSTORE.md). A read-through of all Apple-only code fixed five likely compile errors and four app bugs: the Mac used the phone picker's current choice instead of the session's phone, a full Bluetooth backlog could bring a closed session back, revoking a phone did not tell the session, and Bluetooth data stayed marked active after Bluetooth control was lost. Nothing built yet; minimum versions raised to macOS 14.5 and iOS 17.5 to match the inherited package.

- 2026-12-19 · S1 — Data links now confirm keys before they count: the Mac seals a fixed confirmation record right after the handshake, and the iPhone treats a peer Wi-Fi, USB or Bluetooth data link as ready only when it opens, with a deadline. A replayed handshake can no longer tie up a link, and the iPhone's USB listener holds several pending handshakes instead of the first connection. Wire format version 2. Written by a parallel worker; CI result in the next record. Apple code not yet compiled.

- 2026-12-19 · D1 — Added a seeded soak test that runs hundreds of simulated two-device sessions with random faults and checks the safety rules after every event. It found six defects in the session and gateway logic, now fixed: reconnects that never authenticated could stretch the 30-second grace period or the recovery budget, a path the user's mode no longer allows could stay open, a second proposal could open the same link twice, and the iPhone could keep USB armed after the Mac left USB only. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · W1 — Hardened the peer Wi-Fi link in source: the iPhone keeps trying every advertisement for the session until one passes the encrypted handshake, both ends keep VPN tunnels, cables, cellular and shared Wi-Fi out of the link, the Mac's listener can no longer be held by a stranger, and the Mac treats a reset Bluetooth service as lost control. Both apps now also use the round-3 security, pairing-record and demand work. Linux CI: 338 tests, 1 failure (a test that checked for the wrong text, fixed here). Apple code not yet compiled.

- 2026-12-19 · T1 — Added topspot-trace, a small command-line tool that turns the two devices' exported traces into a Markdown report and CSV for the locked-screen trials and pools trials per variant, refusing any line that looks like an address or identifier. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · D1 — The iPhone now reports what only it can see (bytes queued toward the Mac and bytes arriving from the Internet), and the Mac measures Bluetooth control round trips, so a download the Mac can't see yet can still move the session from Bluetooth to peer Wi-Fi. Both are optional, versioned messages older peers never receive. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · S1 — Closed three more security gaps in source: pairing failures and lockouts now persist across restarts and escalate up to 24 hours, weak (small-order) keys are refused wherever a peer key enters, and revoking a device ends its live control session. Written by a parallel worker; CI result in the next record; app wiring follows.

- 2026-12-19 · U1 — Added the Mac USB path in source: the Mac watches usbmuxd for one iPhone on the cable and, only after the user picks USB only, reaches the iPhone's USB listener and runs the session-bound encrypted handshake before any data. The Mac app compiles only the inherited usbmuxd client, so no hotspot or Android code is linked. Not yet compiled; sandbox access to usbmuxd unverified. Linux CI on the security and demand work: 261 tests, 0 failures.

- 2026-12-19 · I1 — The iPhone gateway now records its own redacted trace, shared only through Share diagnostics, and shows the connected Mac, data link, Bluetooth control, rates, session bytes, heat and battery warnings and a first-run note that Personal Hotspot stays off. Fixed in source: one Mac could resume another Mac's streams, a removed Mac's messages could be accepted during a held session, and a replayed handshake message counted as authentication. A protocol failure now ends the whole session; Stop ends every link, the SOCKS server and the Live Activity. Not yet compiled.

- 2026-12-19 · D1 — Demand now reaches the Auto policy: DemandMeter turns the Mac proxy's byte counters and the Bluetooth queue into one-second samples of what apps offer (not what the link delivers), and the session driver runs through TransportCoordinator with trace events. The Mac menu shows upload and download rates, session bytes and time online. Logic written by a parallel worker; CI result in the next record. Mac code not yet compiled.

- 2026-12-19 · S1 — Added deterministic fuzz and adversarial tests (replay, reflection, revoked keys, cross-session and cross-transport links, every-bit flips) and a threat model in docs/SECURITY.md. The tests exposed three defects, now fixed: the gateway machine accepted control after a reconnect before re-authentication, the record decoder kept going after a bad record, and a handshake reply arriving with records was refused. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · D1 — All four parallel workers' code compiled and passed on first CI run: 219 tests, 0 failures. Fixed the fallback delay they found after a failed promotion.

- 2026-12-19 · B2 — Apps now wait for Bluetooth buffer space instead of dropping encrypted data. Not yet compiled.

- 2026-12-19 · R1 — Added the routing review (docs/ROUTING.md) and RouteJournal, which restores only what Topspot changed, newest first, preserves later user edits and keeps fail-closed separate from intentional disconnect. Written by a parallel worker; no system changes; privileged helper still awaits authorization.

- 2026-12-19 · W2 — Added two-device trace analysis (alignment, outages, nearest-rank reconnect statistics, first failing layer), a one-variable recovery trial matrix, an observation-only iPhone lifecycle tracer and the locked-screen trial procedure. Written by a parallel worker; nothing run on devices.

- 2026-12-19 · D1 — Added TransportCoordinator and fake-clock workload replays against a real gateway machine: demotion, promotion, bursts, backlog, failed-promotion backoff, flapping bounds, fallback, charging, USB only and control loss. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · B2 — Added BLE flow control: control-first pacing on write readiness, cumulative byte-credit grants, bounded buffers, cancellation and metrics, wired into the CoreBluetooth adapters. Written by a parallel worker; CI result in the next record.

- 2026-12-19 · I1 — Added a throttled, non-sensitive iPhone Live Activity and Dynamic Island that ends when the gateway stops. Throttle tested on Linux (141 tests, 0 failures before this change); widget code not yet compiled.

- 2026-12-19 · T1 — Two CI runs failed to compile the new trace test (missing public initializer); fixed. No tests ran in those runs.

- 2026-12-19 · R1 — Added opt-in Mac keep-awake that only prevents idle sleep while traffic flows and releases on low battery or heat; closed-lid support left for a separate decision. Diagnostics export wired to the trace. Policy tested on Linux; Mac code not yet compiled.

- 2026-12-19 · T1 — Added a bounded, typed, redacted event timeline with monotonic times and recovery durations, exportable only by the user. Logic tested on Linux; not yet hooked into the apps.

- 2026-12-19 · M1 — Open streams now resume across a change of link in source: the inherited mux is kept, and both sides exchange stream positions on the new authenticated link. Position records tested on Linux; app wiring not yet compiled.

- 2026-12-19 · W1 — Wrote the step-by-step procedure and pass criteria for the first device demonstration. Not run. Linux CI: 133 tests, 0 failures.

- 2026-12-19 · W1 — Wired the data plane in source: Mac apps use a loopback SOCKS proxy, carried by the inherited mux over the authenticated link, to the iPhone's SOCKS server with strict cellular egress and no listener of its own. Not yet compiled or run on devices.

- 2026-12-19 · N1 — Added a separate Topspot Xcode project with Mac and iPhone apps that link only Topspot code: Bluetooth control, pairing with code confirmation, encrypted links and status. Not yet compiled; app traffic not forwarded yet.

- 2026-12-19 · P1 — Added an explicit Pocket Mode screen with an unlocked warning and brightness and idle restoration. Not yet compiled or measured.

- 2026-12-19 · I1 — Added shared status wording that never presents Bluetooth control as Internet, and fixed-length pairing messages for the control channel. Stream links and adapters passed CI earlier (127 tests, 0 failures).

- 2026-12-19 · W1 — Added the session-bound encrypted stream protocol with exact-byte tests, and Network.framework peer Wi-Fi and USB link adapters that refuse the wrong path. Adapters not yet compiled; no device run.

- 2026-12-19 · S1 — Added the paired-device store with a Keychain implementation (not yet compiled) and a path classifier that refuses shared Wi-Fi or Hotspot as a peer-to-peer link.

- 2026-12-19 · S1 — Pairing flow passed Linux CI: 116 tests, 0 failures in total. Session paused with all work pushed; Apple compilation and device tests remain.

- 2026-12-19 · S1 — Added the pairing window with attempt limits and lockout, and the two-screen confirmation flow that stores a key only after both users confirm. Logic only.

- 2026-12-19 · S1 — Data-link binding passed CI: 109 tests, 0 failures across the Topspot packages. Recorded the decision to extend the inherited mux for session continuity. Paused with resume steps on the board.

- 2026-12-19 · S1 — Data paths now authenticate with their own Noise handshake bound to the control session and agreed transport; sealed record codec for stream links. Control channel and simulation passed CI (102 tests, 0 failures, before this change).

- 2026-12-19 · S1 — Encrypted BLE control channel on Noise KK with a simulated end-to-end negotiation through real framing. Noise and pairing suites passed on Linux CI (93 tests total, 0 failures, before this change). Simulated transport only.

- 2026-12-19 · S1 — Added swift-crypto and a security target with Noise KK link encryption, checked against an independent implementation, and six-digit confirmed pairing. Tests on Linux only; no Keychain or UI yet.

- 2026-12-19 · B1 — Session driver confirmed on Linux CI: 81 tests, 0 failures. Still logic only.

- 2026-12-19 · B1 — Added the session driver that runs the control machine over adapters, with fake-adapter tests. Logic suites passed on Linux CI (77 tests, 0 failures, before this change); Bluetooth adapters still uncompiled. Session paused with resume steps on the board.

- 2026-12-19 · B1 — Added the gateway session machine with tests, plus CoreBluetooth central and peripheral adapters for the Topspot GATT service. The adapters are not yet compiled on an Apple SDK and carry no encryption yet.

- 2026-12-19 · B1 — TopspotCore logic suites pass on Linux CI: 53 tests, 0 failures. No Bluetooth hardware involved.

- 2026-12-19 · B2 — Added MTU-aware BLE fragmentation, bounded reassembly and a control-first outbox with tests. Framing only; no radio yet.

- 2026-12-19 · B1 — First Linux CI build compiled the TopspotCore library; fixed a missing import in the test helpers. No tests had run yet.

- 2026-12-19 · B1 — Added the Foundation-only TopspotCore session machine and BLE control messages with tests for mandatory control, authorization, USB-by-choice and control loss. Logic only; no Bluetooth adapter or device run.

- 2026-12-19 · D1 — Added the Auto demand policy with bounded backoff and fake-clock threshold tests. Logic only; thresholds are untuned hypotheses.

- 2026-12-19 · A1 — Recorded the minimal target graph and license blockers: four inherited packages needed, GPLv2 openvpn and iroh must leave the Topspot graph. Source inspection only.

- 2026-12-19 · L1 — Chose the foreground in-process phone host as the supported first path and recorded inherited platform use. No build or device run.

- 2026-12-19 · A1 — Claimed the dependency trace. Repository verified at 013f191 with no outstanding branches or pull requests. Session has no Swift or Apple toolchain.

- 2026-12-19 · L1 — Claimed the platform review of Network.framework, CoreBluetooth and Network Extension use. Source inspection only.

- 2026-12-18 · P0 — Made Bluetooth control mandatory, corrected AWDL and USB policy, and added per-commit engineering logs. No application code changed.

- 2026-12-18 · P0 — Pinned Passthrough, mapped existing code, separated fork automation and defined acceptance gates. No app changes or device trials.

## Origin and licensing

Topspot is an independent fork of [Passthrough by Dweej Patel](https://github.com/Dweej-Patel/passthrough). This README replaces the upstream project overview for Topspot. See the [original guide](https://github.com/Dweej-Patel/passthrough/blob/c5096aef10e6503a26e3ed9f977a47b51f412022/README.md), [Apache-2.0 license](LICENSE), [NOTICE](NOTICE) and [third-party terms](THIRD_PARTY_NOTICES.md). Inherited documentation, support channels and release instructions describe upstream, not a Topspot release.
