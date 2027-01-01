#!/usr/bin/env bash
# run-368-gate.sh — canonical gate with one fixed log + sentinel for STATUS.md.
#
# Runs the canonical sequence exactly as AGENTS.md defines it (make lint, then
# make test-deep), tees both phases to fixed runs/ paths, and writes
# runs/368-gate.log + runs/368-gate.log.done. It does not weaken, skip, or
# reorder anything; it only records. Refuses to start on a dirty tree or while
# another xcodebuild/xctest is running.
set -uo pipefail

cd "$(dirname "$0")/../.." || exit 99

LOG="runs/368-gate.log"
DONE="${LOG}.done"
LINT_LOG="runs/368-lint.log"
TEST_LOG="runs/368-test-deep.log"
mkdir -p runs
rm -f "$LOG" "$DONE" "$LINT_LOG" "$TEST_LOG"

head=$(git rev-parse HEAD)
branch=$(git rev-parse --abbrev-ref HEAD)
worktree=$(pwd -P)
machine=$(uname -n)

printf 'GATE START %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOG"
printf 'HEAD %s\nBRANCH %s\nWORKTREE %s\nMACHINE %s\n' \
  "$head" "$branch" "$worktree" "$machine" >> "$LOG"

# Clean tracked tree + no non-ignored untracked files (coverage receipt rule).
if [ -n "$(git status --porcelain)" ]; then
  echo "run-368-gate: worktree is not clean; refusing to gate" >&2
  git status --porcelain >&2
  printf '%s %s\n' 99 "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
  exit 99
fi

for cmd in xcodebuild xctest; do
  if pgrep -x "$cmd" >/dev/null; then
    echo "run-368-gate: $cmd is active; refusing to overlap" >&2
    printf '%s %s\n' 75 "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
    exit 75
  fi
done

lint_rc=0
test_rc=0

printf '\n=== make lint ===\n' >> "$LOG"
make lint 2>&1 | tee -a "$LINT_LOG" "$LOG"
lint_rc=${PIPESTATUS[0]}
printf 'make lint exit=%d\n' "$lint_rc" >> "$LOG"

if [ "$lint_rc" -ne 0 ]; then
  printf '\n=== make test-deep (skipped: lint failed) ===\n' >> "$LOG"
  printf 'make test-deep exit=%d\n' "$test_rc" >> "$LOG"
  printf 'GATE RESULT: FAIL\n' >> "$LOG"
  printf 'GATE END %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG"
  printf '%s %s\n' 1 "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
  exit 1
fi

printf '\n=== make test-deep ===\n' >> "$LOG"
make test-deep 2>&1 | tee -a "$TEST_LOG" "$LOG"
test_rc=${PIPESTATUS[0]}
printf 'make test-deep exit=%d\n' "$test_rc" >> "$LOG"

if [ "$lint_rc" -eq 0 ] && [ "$test_rc" -eq 0 ]; then
  printf 'GATE RESULT: PASS\n' >> "$LOG"
  rc=0
else
  printf 'GATE RESULT: FAIL\n' >> "$LOG"
  rc=1
fi

printf 'GATE END %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG"
printf '%s %s\n' "$rc" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
exit "$rc"