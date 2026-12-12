# Local Gates — ApexAgent

GitHub Actions is disabled on this account (since Dec 11, 2026). Until it is
reinstated, local gates replace CI. These rules govern every change that lands
on `main` in the meantime.

## Merge rule

Daniel reviews and merges. No agent merges, ever — exceptions only
per-occasion from Daniel in chat. The three checks below are prerequisites
for a merge, never a substitute for Daniel's authorization:

1. Local gate green on the exact head being merged (`make lint`, build, and
   `make test-deep`, exit 0).
2. Codex review completed clean on that head — zero findings, zero unresolved
   threads. An absent, failed, or still-running Codex review is not a pass.
3. Secrets pass on the full diff — no keys, tokens, or credential-bearing
   URLs anywhere in the change or its comments.

When Daniel authorizes the merge, it goes via admin bypass (required checks
cannot report while Actions is disabled). Verify `base.ref` is `main` before
merging, pin the head SHA, and confirm `main` actually moved afterward —
"merged: true" into a stack branch is not main. No stacked PRs.

## Running the gate

- One Mac gate at a time across all projects. Before starting, check
  `pgrep -x xcodebuild` (exact-name match only, never `pgrep -f`) and wait if
  another gate is running. Measurement gates need a fully idle machine.
- Work in a fresh worktree from `origin/main` on its own branch
  (`git worktree list` first; reuse an existing worktree for the same job and
  say so). Do not disturb other checkouts or uncommitted work.
- Canonical gate is `make lint` then `make test-deep` (AGENTS.md), with the
  build checked as part of the run: `make lint`, then
  `xcodebuild -project ApexAgent.xcodeproj -scheme ApexAgent -destination 'platform=macOS' build`,
  then `make test-deep`. State the exact commands you ran.
- Capture the full log, exit code, and totals (total / passed / failed /
  expected failures / skipped). Explain every skip. The bar is zero-flake:
  0 failed, 0 expected failures, no unexplained skips.
- Long runs write a fixed-path log plus a `<log>.done` sentinel (exit code +
  timestamp). One blocking wait sized to the run; no timer polling.

## Evidence

Post an evidence comment on the PR before asking for a merge: head SHA,
machine, exact commands, exit codes, and test totals. If the gate fails, post
the failing tests and error lines instead. Do not re-run to chase green, and
do not edit code or tests to force a pass.

## Tests are add-only

Never weaken, delete, skip, gate, or raise a timeout/budget to force green
without Daniel's explicit decision. A budget raise needs written justification,
never a bare number bump. New tests must actually run — verify them in the
gate log by display name, and register new files in `project.pbxproj` (all
four sections) or they are silently excluded.

## Codex reviews

Read Codex's verdict in the PR comments (the summary comment's STATE block
carries `code_review` status and findings flags) plus any review threads.
Verify each finding first-hand against the code before acting on it; unresolved
findings block the merge. Send only one `@codex` request at a time.

## Hygiene

- Never print credential-bearing URLs or token values in reports, logs,
  issues, or PR bodies. Real email addresses stay out of git config and
  commit attribution — use the GitHub noreply address.
- Every brief and issue states its type up front — Goal, Problem, or Feature —
  with a clear objective and checkable done-criteria. Issue numbers always
  carry their short title.
- Agents may open/update PRs and file issues automatically. Daniel merges;
  an agent merges only when Daniel explicitly authorizes it in chat for that
  occasion. Never click Review/Accept in Antigravity.
