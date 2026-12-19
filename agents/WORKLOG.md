# Topspot · engineering log

Append chronologically. Read [the recording rules](../AGENTS.md) and [current claims](BOARD.md). This log begins with the logging policy; earlier project setup is recorded in Git and README.

## 2026-12-18 · P0 · maintainer · main · done
- Work: Reviewed 2dafc8c, corrected README, roadmap, design and trial protocol to distinguish mandatory BLE control from AWDL-first traffic and optional USB. Added CLAUDE.md, recording rules, map, board and progress checker so one logged change cannot cover unlogged work commits.
- Evidence: python3 agents/test_progress.py reproduced acceptance of a missing record before the change. Afterward all seven isolated Git checks passed, including rejected rewrites, incomplete records, mismatched IDs and an unlogged second commit. No application or device tests.
- Blockers: Apple build graph, permitted runtime and physical transport behavior remain unverified.
- Next: Claim A1.1 and inspect project.yml against package products and copy phases. Keep mandatory BLE control in the first implementation slice. If a checker defect appears, add a failing fixture and repair it without bypassing the gate.

## 2026-12-19 · A1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Claimed the scoped A1.1 dependency trace. Verified the repository state first: main and the session branch both at 013f191, baseline/passthrough at c5096ae, no open or closed pull requests, no commits from an earlier interrupted session.
- Evidence: git fetch and git ls-remote showed only main, baseline/passthrough and this branch. python3 agents/test_progress.py passed 7 of 7. Environment is Ubuntu 24.04 x86_64 Linux with Python 3, git and gh. No swift, xcodebuild or xcodegen; the swift.org toolchain download was refused by this session's network policy, and the Docker daemon is not running. No Apple build is possible here.
- Blockers: No Swift compiler, so new Swift sources cannot be compiled or tested in this session unless a toolchain host is allowed or a Linux CI job runs them.
- Next: Trace project.yml targets to package products, copy phases and Vendor binaries; record the minimal Topspot graph in docs/UPSTREAM.md.

## 2026-12-19 · L1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Claimed the L1.1 platform review: map how inherited sources use Network.framework, CoreBluetooth and Network Extension, and which phone host each lifecycle may legitimately use.
- Evidence: Source inspection only. No Apple SDK, simulator, signing or device available.
- Blockers: Background and locked behavior need signed builds and physical devices.
- Next: Write the capability matrix in docs/UPSTREAM.md and name the supported foreground path in docs/DESIGN.md.

## 2026-12-19 · A1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Traced project.yml, Package.swift, imports, scripts and Vendor/ and recorded the minimal graph in docs/UPSTREAM.md. Topspot needs PassthroughCore, PhoneTransport, PassthroughUI and HelperLogic only. Blocking couplings: iroh-ffi is a package-wide dependency, the Mac app copies the GPLv2 openvpn binary, and SessionCoordinator and AppModel own shell, VPN, ADB and hotspot features. HotspotGuard is marked for review as possibly protective rather than deleted.
- Evidence: Source and grep inspection of 013f191 with file:line references in docs/UPSTREAM.md. Nothing compiled or linked. Classifications other than the GPL finding are inferences from source.
- Blockers: A1.2 needs a Mac with Xcode. A1.1 isolation of unapproved components is N1 work and not done.
- Next: N1 adds Topspot targets that link the four packages without Vendor/VPNEngines copy phases.

## 2026-12-19 · L1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Recorded inherited Network.framework, trust and hosting behavior and a capability table in docs/UPSTREAM.md. Decided the supported first phone host is InProcessHost in the foreground; ExtensionHost is a dummy tunnel excluded by TN3120. Peer-to-peer is off by default upstream and cellular-only egress is optional with a silent 10 s fallback, both of which Topspot must change.
- Evidence: Source inspection only. No Apple SDK, signing, simulator or device.
- Blockers: Background, locked and AWDL path behavior need signed builds on the test devices.
- Next: L1.2 foreground echo on a Personal Team build once a Mac is available.
