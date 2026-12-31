#!/bin/bash
# test-deep.sh — canonical deep test runner with a zero-warning diagnostic audit.
#
# Preserves the existing test-deep steps (coverage receipt begin, xcodebuild test,
# xcresult summary --prune --strict, coverage receipt finish) and adds a fixed-path
# log plus a zero-warning audit on the xcodebuild output.
set -uo pipefail

cd "$(dirname "$0")/../.." || exit 99

mkdir -p build runs
rm -rf build/ApexAgent-UnitTests.xcresult
LOG="runs/test-deep.gate.log"
RAW_LOG="runs/test-deep.xcodebuild.log"
DONE="${LOG}.done"

finish() {
  local status=$?
  printf '\n===== GATE FINAL exit=%d =====\n' "$status" >> "$LOG" 2>/dev/null || true
  printf '%s %s\n' "$status" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rm -f "$DONE" "${RAW_LOG}.done"
: > "$LOG"
: > "$RAW_LOG"

log_phase() {
  printf '\n===== PHASE %s =====\n' "$1" | tee -a "$LOG"
}

run_logged_phase() {
  local name="$1"; shift
  log_phase "$name"
  local rc=0
  "$@" 2>&1 | tee -a "$LOG"
  rc=${PIPESTATUS[0]}
  printf 'PHASE %s exit=%d\n' "$name" "$rc" >> "$LOG"
  return "$rc"
}

run_logged_phase "coverage-begin" python3 -B Tools/scripts/coverage_receipt.py begin build/ApexAgent-UnitTests.xcresult
BEGIN_STATUS=$?
if [ "$BEGIN_STATUS" -ne 0 ]; then
  printf 'GATE RESULT: FAIL phase=coverage-begin exit=%d\n' "$BEGIN_STATUS" | tee -a "$LOG"
  exit "$BEGIN_STATUS"
fi

log_phase "xcodebuild"
xcodebuild test -project ApexAgent.xcodeproj -scheme ApexAgent \
  -testPlan ApexAgent-UnitTests -destination "platform=macOS" \
  -resultBundlePath build/ApexAgent-UnitTests.xcresult 2>&1 | tee "$RAW_LOG"
STATUS=${PIPESTATUS[0]}
printf 'PHASE xcodebuild exit=%d\nraw_log=%s\n' "$STATUS" "$RAW_LOG" >> "$LOG"
if [ "$STATUS" -ne 0 ]; then
  printf '\n===== xcodebuild failure tail (last 120 lines) =====\n' >> "$LOG"
  tail -n 120 "$RAW_LOG" >> "$LOG" 2>&1 || true
  printf '===== end xcodebuild failure tail =====\n' >> "$LOG"
  run_logged_phase "audit" ./Tools/scripts/zero-warning-gate.sh --log "$RAW_LOG" || true
  run_logged_phase "coverage-finish" python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult || true
  printf 'GATE RESULT: FAIL phase=xcodebuild exit=%d\n' "$STATUS" | tee -a "$LOG"
  exit "$STATUS"
fi

run_logged_phase "xcresult-report" ./Tools/scripts/xcresult-report.sh build/ApexAgent-UnitTests.xcresult --prune --strict
REPORT_STATUS=$?
if [ "$REPORT_STATUS" -ne 0 ]; then
  run_logged_phase "audit" ./Tools/scripts/zero-warning-gate.sh --log "$RAW_LOG" || true
  run_logged_phase "coverage-finish" python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult || true
  printf 'GATE RESULT: FAIL phase=xcresult-report exit=%d\n' "$REPORT_STATUS" | tee -a "$LOG"
  exit "$REPORT_STATUS"
fi

run_logged_phase "audit" ./Tools/scripts/zero-warning-gate.sh --log "$RAW_LOG"
AUDIT_STATUS=$?
if [ "$AUDIT_STATUS" -ne 0 ]; then
  run_logged_phase "coverage-finish" python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult || true
  printf 'GATE RESULT: FAIL phase=audit exit=%d\n' "$AUDIT_STATUS" | tee -a "$LOG"
  exit "$AUDIT_STATUS"
fi

# Every skip / expected failure in the plan must be classified in the registry,
# so the gate log explains its own "99%" instead of hiding an unexplained skip.
run_logged_phase "skips" python3 -B Tools/scripts/skip-report.py \
  --xcresult build/ApexAgent-UnitTests.xcresult
SKIPS_STATUS=$?
if [ "$SKIPS_STATUS" -ne 0 ]; then
  run_logged_phase "coverage-finish" python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult || true
  printf 'GATE RESULT: FAIL phase=skips exit=%d\n' "$SKIPS_STATUS" | tee -a "$LOG"
  exit "$SKIPS_STATUS"
fi

run_logged_phase "coverage-finish" python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult
FINISH_STATUS=$?
if [ "$FINISH_STATUS" -ne 0 ]; then
  printf 'GATE RESULT: FAIL phase=coverage-finish exit=%d\n' "$FINISH_STATUS" | tee -a "$LOG"
  exit "$FINISH_STATUS"
fi

printf 'GATE RESULT: PASS\n' | tee -a "$LOG"
exit 0