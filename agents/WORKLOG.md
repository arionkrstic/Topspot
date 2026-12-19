# Topspot · engineering log

Append chronologically. Read [the recording rules](../AGENTS.md) and [current claims](BOARD.md). This log begins with the logging policy; earlier project setup is recorded in Git and README.

## 2026-12-18 · P0 · maintainer · main · done
- Work: Reviewed 2dafc8c, corrected README, roadmap, design and trial protocol to distinguish mandatory BLE control from AWDL-first traffic and optional USB. Added CLAUDE.md, recording rules, map, board and progress checker so one logged change cannot cover unlogged work commits.
- Evidence: python3 agents/test_progress.py reproduced acceptance of a missing record before the change. Afterward all seven isolated Git checks passed, including rejected rewrites, incomplete records, mismatched IDs and an unlogged second commit. No application or device tests.
- Blockers: Apple build graph, permitted runtime and physical transport behavior remain unverified.
- Next: Claim A1.1 and inspect project.yml against package products and copy phases. Keep mandatory BLE control in the first implementation slice. If a checker defect appears, add a failing fixture and repair it without bypassing the gate.
