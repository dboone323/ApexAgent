#!/bin/bash
# Synthetic regression test for zero-warning-gate.sh.
# Proves the exact ChatProbe skip notice is out-of-scope runtime noise while a
# real source-anchored compiler error containing the same words still fails.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GATE="$SCRIPT_DIR/zero-warning-gate.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail=0

pass_case() {
  local name="$1" log="$2"
  if "$GATE" --log "$log" >"$tmp/out" 2>&1; then
    echo "PASS: $name"
  else
    echo "FAIL: $name (gate exited non-zero)"
    cat "$tmp/out"
    fail=1
  fi
}

fail_case() {
  local name="$1" log="$2"
  if "$GATE" --log "$log" >"$tmp/out" 2>&1; then
    echo "FAIL: $name (gate unexpectedly passed)"
    cat "$tmp/out"
    fail=1
  elif ! grep -q 'UNEXCLUDED COMPILER ERROR' "$tmp/out"; then
    echo "FAIL: $name (gate failed but did not report an unexcluded compiler error)"
    cat "$tmp/out"
    fail=1
  else
    echo "PASS: $name"
  fi
}

cat > "$tmp/probe.log" <<'EOF'
[PROBE] no installed model supports completion+tools; skipping live chat test.
[PROBE] Ollama probe failed with error: Error Domain=OllamaAgentEngine Code=404 "Ollama returned HTTP 404" UserInfo={NSLocalizedDescription=Ollama returned HTTP 404}; skipping probe.
EOF
pass_case "exact ChatProbe skip notices are runtime noise" "$tmp/probe.log"

cat > "$tmp/compiler-current.log" <<'EOF'
/tmp/Foo.swift:10:5: error: [PROBE] no installed model supports completion+tools; skipping live chat test
EOF
fail_case "compiler error with current probe wording still fails" "$tmp/compiler-current.log"

cat > "$tmp/compiler-old.log" <<'EOF'
/tmp/Bar.swift:20:2: error: [PROBE] Ollama probe failed with error: ...; skipping probe
EOF
fail_case "compiler error with old probe wording still fails" "$tmp/compiler-old.log"

exit "$fail"