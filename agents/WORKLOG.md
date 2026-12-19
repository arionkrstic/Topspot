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
