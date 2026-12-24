# PROGRESS — Agent-text audit + ablation eval (2026-12-04)

## Requested outcome
Audit all unstructured agent-facing text (docs/rules/skills), convert enforceable rules to code/lints/tests,
prune dead prose, prove empirically which text earns its context window via blinded ablation eval,
report scorecard, delete what fails the pre-registered prune rule.

## Constraints
- Main working tree has an UNCOMMITTED feature diff (Reels sync, rear surround, icons, 57 files). DO NOT TOUCH, commit, or delete it. All audit/eval work happens in worktrees from HEAD (cf61275).
- Swift/Xcode builds stay on the Mac. Check `pgrep -fl "swift-build|swift-test|xcodebuild"` before builds.
- Never push without yes. Work on local branch only.

## Key findings so far
- Repo has NO AGENTS.md, no cursor rules, no skills dir. Agent-facing text = markdown docs (~113KB first-party).
- docs/v2/* (VALIDATION 26KB, CHROME-SYNC 14KB, ENGINE 12.5KB, VOLUME 12KB, PLAN 7.5KB) are mostly dated evidence logs / completed plans, partly stale and self-contradictory (VOLUME.md says master^0.7 on line 5, masterExponent=1 on line 70).
- chrome-extension/README.md has ~120 lines of per-version changelog restating git history.
- VERIFICATION.md is a stale Sept-13 evidence record (42 tests; now 86).
- scripts/check.sh is the real enforcement; docs/ci/ci.yml exists but is NOT activated (needs maintainer copy).
- Bridge contract (compatibility.md) has tests: Tests/BeamEngineTests/SyncHTTPRequestTests.swift.

## Eval design (pre-registered)
- Task S (Swift): eval-base reverts MuteHold+FloorSync (quiet-end smoothing) incl. their tests; hidden probes = original tests + detail probes from VOLUME.md contract (0.5s hold, roomDelay-0.25s, loud-mute immediate, browser cut never held, only gain-change held).
- Task E (JS): revert a tested extension behavior; hidden probes = its regressions.
- Conditions: A = full docs (HEAD), B = domain-only docs, C = minimal root only.
- 3 fresh isolated replicates per condition; worktrees differ ONLY in text files.
- Blinded judge (separate subagent) grades anonymized diffs; automated probe tests are the objective rubric.
- Prune rule: drop the larger text set unless its median score beats the smaller set by >= 2 points (score 0-10 = 0.7*probe_pass_rate*10 + 0.3*judge).
- Leak audit: query opencode session DB for files actually opened per replicate.
- Recurring failures become tests/lints, not prose.

## Status
- [x] Inventory read (all first-party md docs read)
- [x] Eval bases built + verified (S: swift test passes; app target broken AT HEAD for unrelated reasons - uncommitted diff is the fix; E: 82 node tests pass)
- [x] Probes built + verified (S probes pass vs original impl, 11+4+3; E probe fails without guard = discriminates)
- [x] Pre-registered prune rule written: /Users/michael/Projects/dali-runs/PREREGISTER.md
- [x] Condition snapshots (parentless, neutral messages): conditions.json
- [x] Enforcement: scripts/tests/doc-hygiene.py (links + no personal paths) added to check.sh on audit/text-prune branch; QuietEndProbeTests.swift copied to prune tree (compiles vs identical sources)
- [ ] Run eval replicates — E lane: A1 done (probe PASS 84/84, 0 docs opened); B1 running (ses_dbde02fabffeCHNL4H4f0e497O). S lane: A1 running (ses_dbe03761cffeeCBX92SYmUWUGK). Then B,C x3 each per lane.
- [x] Leak-audit tool fixed (tool calls live in session_message.data content items, key "name"); E-A1 audit: 0 md opened via 20 tool calls.
- [ ] Score probes + blind judge + leak audit (opencode DB)
- [x] Prune committed on audit/text-prune (406e3eb): -815/+192 lines; doc-hygiene lint passes on pruned tree (16 md files)
- [ ] Final report

## Iteration bookkeeping (per lane, sequential)
- Before each replicate: git checkout --detach <cond sha> (from conditions.json); verify clean.
- After replicate: copy probes (S: probes/s/*.swift -> Tests/BeamEngineTests/; run swift test --filter per class; E: append probes/e-original-test.js.txt -> node --test), record scores, save git diff (git add -A; git diff --cached <cond-sha>), then git checkout -q -B runs/<task>-<cond><n> to bank the run, then next condition.
- S lane shas: A=72a71e5 B=4577211 C=8bcce39. E lane shas: A=3cfffb3 B=4d49545 C=eed63f4.
- Order per lane: A1 B1 C1 A2 B2 C2 A3 B3 C3.
- NEVER git clean in eval worktrees (guardrail). Bank runs with commits.