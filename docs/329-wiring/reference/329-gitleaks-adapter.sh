#!/bin/sh
# 329-gitleaks-adapter.sh — file-scoped gitleaks adapter for incremental_audit.py.
#
# Contract consumed by incremental_audit.py --scanner:
#   0   clean: every target scanned, valid JSON report, zero findings
#   27  leaks: at least one target produced a valid report with findings
#   2   incomplete: timeout, unreadable/non-regular target, launcher failure,
#       empty/unreadable report, or a report that is not a JSON array of
#       objects with a non-empty RuleID
#
# Exit 2 is never treated as clean by the runner. gitleaks runs with
# --redact=100 and its stdout/stderr are discarded, so secret values are not
# emitted by the adapter.

set -u

scanner=${1-}
config=${2-}
shift 2 2>/dev/null || exit 2
[ -n "$scanner" ] && [ -n "$config" ] || exit 2
[ "$#" -gt 0 ] || exit 2

budget=${GITLEAKS_ADAPTER_TIMEOUT:-30}
case "$budget" in
  ''|*[!0-9]*|0) exit 2 ;;
esac

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/gitleaks-adapter.XXXXXX") || exit 2
trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM

validate_report() {
  python3 - "$1" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(2)

if not isinstance(data, list):
    sys.exit(2)

for item in data:
    if not isinstance(item, dict):
        sys.exit(2)
    rule_id = item.get("RuleID")
    if not isinstance(rule_id, str) or not rule_id:
        sys.exit(2)

sys.exit(27 if data else 0)
PY
}

for target in "$@"; do
  case "$target" in
    /*|../*|*/../*|..) exit 2 ;;
  esac
  [ -f "./$target" ] && [ ! -L "./$target" ] || exit 2

  report="$tmpdir/report.json"
  : > "$report" || exit 2

  # Per-file scanning keeps the adapter file-scoped; gitleaks does not define
  # unambiguous multi-positional path behavior for `dir`.
  "$scanner" dir --config "$config" --redact=100 --timeout "$budget" \
    --exit-code 27 --no-banner --no-color -f json -r "$report" "./$target" \
    >/dev/null 2>&1 &
  pid=$!

  # Hard watchdog: a hanging scanner is incomplete, never a false clean.
  # fds are detached so a watchdog left behind cannot hold a caller's pipe open.
  ( sleep "$budget"; kill -9 "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  watchdog=$!

  wait "$pid"
  rc=$?
  kill "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null

  # gitleaks: 0 = clean, 27 = leaks. Anything else is a launcher/internal failure.
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 27 ]; then
    exit 2
  fi

  validate_report "$report"
  shape=$?
  if [ "$shape" -eq 2 ]; then
    exit 2
  fi
  if [ "$shape" -eq 27 ]; then
    exit 27
  fi
  if [ "$rc" -eq 27 ]; then
    # gitleaks reported leaks but the JSON report was empty: inconsistent, not clean.
    exit 2
  fi
done

exit 0