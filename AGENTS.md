# Topspot · contributor agreement

1. Read agents/BOARD.md and agents/MAP.md, inspect Git status and consult the relevant README gate. Claim ID, owner, branch, paths and next check. Coordinate overlaps; preserve unrelated edits. No unrequested delegation.
2. Apply docs/DESIGN.md and docs/UPSTREAM.md before prototypes. Prefer native adapters, no personal code or unapproved dependencies. No hotspot, fake background activity or mandatory cloud. Preserve notices and mark modified upstream files. Never advance the baseline or merge upstream blindly.
3. Test small changes including denial, recovery and failure. Separate simulated results from physical evidence. This fork is public. No private paths, secrets, destinations, device identifiers or raw logs. Plans never authorize hardware changes, purchases, releases or upstream submissions.
4. Every session, including blockers, refresh README parent state, granular checks and dated Progress plus the board. On interruption record last verified step, blocker and exact resume action. Clear finished claims. Maintain the map, decisions and sanitized evidence.
5. Enable `git config --local core.hooksPath .githooks` once per clone. Review staged files and run `sh .githooks/pre-commit`. Every work commit updates both README and board. CI checks ranges, not feature truth. Respect push permissions, verify remote HEAD, homepage and checks. Keep separate local milestone history.
## Required engineering record · all humans and agents

This rule applies to every work session, including research, failed attempts, reviews, partial work and interruptions. A chat summary is not a handoff. Keep a public, factual engineering record, not private thoughts, prompts, billing details, raw output or personal data.

- Before substantive work, claim the task on `agents/BOARD.md` with roadmap ID, owner, branch, files, last verified state, next check and blocker. Append a start record to `agents/WORKLOG.md`. Publish a small claim checkpoint on your authorized branch so another contributor can see it. If write access is unavailable, preserve a local patch and report that visibility is blocked.
- As work proceeds, record each meaningful experiment, decision, failed approach, fix, test and change of direction. Refresh the active claim and checkpoint at logical boundaries, before switching tasks, before long waits and before stopping. No huge end-of-session reconstruction. Link concise sanitized evidence under `evidence/` for long results. Identify source revision, environment and what evidence actually proves. Preserve authorship and prior entries. Correct mistakes by appending a correction.
- Every work commit must change `README.md` (dated Progress line and accurate gate state), `agents/BOARD.md` (current state) and `agents/WORKLOG.md` (append only). Match milestone ID and date across progress and log. Keep unrelated prior checked items intact. Use Git history for the current commit ID rather than trying to embed its own hash. Do not weaken, skip or bypass checks.
- At handoff leave the exact next runnable command or experiment, remaining risk and rollback. Mark incomplete work paused or blocked; clear finished claims. Report branch, pushed SHA, PR and actual checks privately to the requester. A branch is not merged work. Do not claim a device pass from a mock, simulator, compile or documentation check.

README Progress format: `- YYYY-MM-DD · B1.1 — Short factual update.` Use the actual date and ID. Append this record with real values and each field on its own line:

```markdown
## YYYY-MM-DD · B1.1 · owner · branch · active
- Work: Goal, action, paths and decision with rationale.
- Evidence: Commands, actual results, failures, counts, skipped checks and evidence links.
- Blockers: What failed or remains unknown, or none.
- Next: Precise resume step and rollback if applicable.
```

States: `active`, `paused`, `blocked`, `done`. Run `python3 agents/test_progress.py` for guard tests. Local checks inspect the index. The progress workflow checks each non-merge work commit in a pull request to main or a push to main. It verifies structure, not truth or branch protection. Reviewers must check substance. Never put unlogged work in a merge commit.
