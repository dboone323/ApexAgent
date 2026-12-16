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
LOG="runs/test-deep.xcodebuild.log"
DONE="${LOG}.done"

finish() {
  local status=$?
  printf '%s %s\n' "$status" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DONE"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rm -f "$DONE"
: > "$LOG"

python3 -B Tools/scripts/coverage_receipt.py begin build/ApexAgent-UnitTests.xcresult
BEGIN_STATUS=$?
if [ "$BEGIN_STATUS" -ne 0 ]; then
  echo "coverage receipt begin failed ($BEGIN_STATUS); refusing to run the gate." >&2
  exit "$BEGIN_STATUS"
fi

xcodebuild test -project ApexAgent.xcodeproj -scheme ApexAgent \
  -testPlan ApexAgent-UnitTests -destination "platform=macOS" \
  -resultBundlePath build/ApexAgent-UnitTests.xcresult 2>&1 | tee "$LOG"
STATUS=${PIPESTATUS[0]}

if [ "$STATUS" -ne 0 ]; then
  echo "xcodebuild failed ($STATUS); auditing the log for diagnostics before exiting." >&2
  ./Tools/scripts/zero-warning-gate.sh --log "$LOG" || true
  exit "$STATUS"
fi

./Tools/scripts/xcresult-report.sh build/ApexAgent-UnitTests.xcresult --prune --strict
REPORT_STATUS=$?

./Tools/scripts/zero-warning-gate.sh --log "$LOG"
AUDIT_STATUS=$?

python3 -B Tools/scripts/coverage_receipt.py finish build/ApexAgent-UnitTests.xcresult
FINISH_STATUS=$?

if [ "$REPORT_STATUS" -ne 0 ]; then exit "$REPORT_STATUS"; fi
if [ "$AUDIT_STATUS" -ne 0 ]; then exit "$AUDIT_STATUS"; fi
exit "$FINISH_STATUS"