#!/bin/bash
# zero-warning-gate.sh — fail the build/App Intents diagnostic surface on anything
# not explicitly excluded with a written reason.
#
# Scope:
#   * Compiler/build diagnostics (source-anchored or tool-anchored warnings/errors).
#   * App Intents runtime connection diagnostics (com.apple.linkd.autoShortcut).
#   Timestamped xctest-host log lines that are neither of the above are runtime noise
#   and are counted but not treated as build/App Intents diagnostics.
#
# Usage:
#   zero-warning-gate.sh --log <path> [--exclusions <tsv>]
#
# Exit 0 only when every in-scope diagnostic is matched by an exclusion with a
# non-empty written reason, and every required exclusion actually matched.
# Compiler errors are never excluded; App Intents runtime errors require a reason
# because they are environmental, not implementation diagnostics.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
EXCLUSIONS="${EXCLUSIONS:-$SCRIPT_DIR/../zero-warning-exclusions.tsv}"
usage() {
  echo "usage: $0 --log <path> [--exclusions <tsv>]" >&2
}

LOG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --log)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        usage
        exit 2
      fi
      LOG="$2"; shift 2
      ;;
    --exclusions)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        usage
        exit 2
      fi
      EXCLUSIONS="$2"; shift 2
      ;;
    -h|--help)
      echo "usage: $0 --log <path> [--exclusions <tsv>]"
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$LOG" ]; then
  usage
  exit 2
fi
if [ ! -f "$LOG" ]; then
  echo "ERROR: log not found: $LOG" >&2
  exit 2
fi
if [ ! -f "$EXCLUSIONS" ]; then
  echo "ERROR: exclusions file not found: $EXCLUSIONS" >&2
  exit 2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

all="$work/all.txt"
compiler="$work/compiler.txt"
appintents="$work/appintents.txt"
runtime_other="$work/runtime_other.txt"
matched="$work/matched.txt"
: > "$matched"

# Every line carrying a diagnostic keyword.
grep -nE '(warning|error): ' "$LOG" > "$all" 2>/dev/null || true

# Timestamped xctest-host lines are runtime logs, not compiler diagnostics.
runtime_prefix='^[0-9]+:[0-9]{4}-[0-9]{2}-[0-9]{2} .*xctest\['
# App Intents runtime connection to the LinkD autoShortcut service.
appintents_pattern='com\.apple\.linkd\.autoShortcut'

# Only runtime xctest-host lines carrying the service are App Intents runtime
# diagnostics. A source-anchored compiler warning that merely mentions the
# service stays in the compiler scope and must be excluded on its own terms.
grep -vE "$runtime_prefix" "$all" > "$compiler" 2>/dev/null || true
grep -E "$runtime_prefix" "$all" | grep -E "$appintents_pattern" > "$appintents" 2>/dev/null || true
grep -E "$runtime_prefix" "$all" | grep -vE "$appintents_pattern" > "$runtime_other" 2>/dev/null || true

# ChatProbe prints an exact [PROBE] skip notice when no Ollama model supports
# tools. That is test-host runtime output, not a compiler diagnostic. Match only
# the exact bare notice shapes; a source-anchored compiler error containing the
# same words must stay in compiler scope and fail the gate.
probe_notice_pattern='^[0-9]+:\[PROBE\] (no installed model supports completion\+tools; skipping live chat test\.|Ollama probe failed with error:.*skipping probe\.)$'
grep -vE "$probe_notice_pattern" "$all" | grep -vE "$runtime_prefix" > "$compiler"
grep -E "$probe_notice_pattern" "$all" >> "$runtime_other"

total=0
excluded=0
unexcluded=0
compiler_errors=0

process_line() {
  local full="$1" kind="$2" is_error=0
  local matched_pattern="" matched_reason="" matched_ref="" matched_required=""

  if printf '%s' "$full" | grep -qE '(^|[: ])error: '; then
    is_error=1
  fi

  # Compiler errors are never excludable, even when a build-scope pattern matches.
  if [ "$kind" = "compiler" ] && [ "$is_error" -eq 1 ]; then
    unexcluded=$((unexcluded + 1))
    compiler_errors=$((compiler_errors + 1))
    printf 'UNEXCLUDED COMPILER ERROR: %s\n' "$full" >&2
    return
  fi

  while IFS='|' read -r pattern scope reason ref required || [ -n "${pattern:-}" ]; do
    [ "$pattern" = "pattern" ] && [ "$scope" = "scope" ] && continue
    [ -z "${pattern:-}" ] && continue
    case "$pattern" in \#*) continue ;; esac
    if [[ "$full" =~ $pattern ]]; then
      case "$scope" in
        *runtime*|*appintent*|*connection*)
          [ "$kind" = "appintents" ] || continue
          ;;
        *compiler*|*build*)
          [ "$kind" = "compiler" ] || continue
          ;;
      esac
      matched_pattern="$pattern"
      matched_reason="$reason"
      matched_ref="$ref"
      matched_required="$required"
      break
    fi
  done < "$EXCLUSIONS"

  if [ -z "$matched_pattern" ]; then
    unexcluded=$((unexcluded + 1))
    if [ "$kind" = "compiler" ] && [ "$is_error" -eq 1 ]; then
      compiler_errors=$((compiler_errors + 1))
      printf 'UNEXCLUDED COMPILER ERROR: %s\n' "$full" >&2
    else
      printf 'UNEXCLUDED %s DIAGNOSTIC: %s\n' "$(printf '%s' "$kind" | tr 'a-z' 'A-Z')" "$full" >&2
    fi
    return
  fi

  if [ -z "${matched_reason:-}" ]; then
    unexcluded=$((unexcluded + 1))
    printf 'EXCLUSION WITH EMPTY REASON: %s\n' "$full" >&2
    return
  fi

  excluded=$((excluded + 1))
  printf '%s\t%s\n' "$matched_pattern" "${matched_required:-0}" >> "$matched"
  printf 'EXCLUDED [%s]: %s\n' "${matched_ref:-unspecified}" "$full" >&2
}

while IFS= read -r line; do
  [ -z "$line" ] && continue
  total=$((total + 1))
  process_line "${line#*:}" compiler
done < "$compiler"

while IFS= read -r line; do
  [ -z "$line" ] && continue
  total=$((total + 1))
  process_line "${line#*:}" appintents
done < "$appintents"

# Required exclusions must actually match, or the allowlist is stale.
while IFS='|' read -r pattern scope reason ref required || [ -n "${pattern:-}" ]; do
  [ "$pattern" = "pattern" ] && [ "$scope" = "scope" ] && continue
  [ -z "${pattern:-}" ] && continue
  case "$pattern" in \#*) continue ;; esac
  [ "${required:-0}" = "1" ] || continue
  if ! ZW_PATTERN="$pattern" awk -F'\t' '$1 == ENVIRON["ZW_PATTERN"] && $2 == 1 { found = 1 } END { exit !found }' "$matched"; then
    unexcluded=$((unexcluded + 1))
    printf 'STALE REQUIRED EXCLUSION (no matching diagnostic): %s\n' "$pattern" >&2
  fi
done < "$EXCLUSIONS"

echo "---"
echo "Zero-warning audit: $total in-scope diagnostic line(s); $excluded excluded with reason(s); $unexcluded unexcluded."
echo "Compiler/build diagnostics: $(wc -l < "$compiler" | tr -d ' '); App Intents runtime diagnostics: $(wc -l < "$appintents" | tr -d ' '); out-of-scope runtime log lines: $(wc -l < "$runtime_other" | tr -d ' ')."
if [ "$unexcluded" -ne 0 ] || [ "$compiler_errors" -ne 0 ]; then
  echo "RESULT: FAIL — diagnostics require source fixes or explicit, reasoned exclusions."
  exit 1
fi
echo "RESULT: PASS — no unexcluded build/App Intents diagnostics."
exit 0