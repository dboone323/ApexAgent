#!/bin/bash
# Opt-in #113: execute the exact prepared Xcode test build from this checkout.
set -euo pipefail
umask 077

if [ "$#" -ne 2 ] || [ ! -f "$1" ] || [ -e "$2" ]; then
    echo 'Usage: verify-native-behavior.sh path/to/ApexAgent.xctestrun new-output-directory' >&2
    exit 64
fi
xctestrun="$1"
out="$2"
mkdir -m 700 "$out"
log="$out/native-behavior.log"
bundle="$out/native-behavior.xcresult"

# Publish the outcome of the whole gate, not just xcodebuild. Rename within
# the output directory so a reader never sees a partially written sentinel.
finish() {
    local gate_status=$?
    local completed_at
    if ! completed_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ') ||
        ! printf '%s\n%s\n' "$gate_status" "$completed_at" > "$log.done.tmp" ||
        ! /bin/mv "$log.done.tmp" "$log.done"; then
        echo 'Could not write native behavior gate completion sentinel' >&2
        if [ "$gate_status" -eq 0 ]; then
            exit 1
        fi
    fi
    exit "$gate_status"
}
trap finish EXIT

status=0
TEST_RUNNER_APEX_BEHAVIOR_GATE=1 /usr/bin/xcrun xcodebuild test-without-building \
    -xctestrun "$xctestrun" -destination 'platform=macOS,arch=arm64' \
    -parallel-testing-enabled NO -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
    '-only-testing:ApexAgentTests/ModelEvaluationsTests/nativePromptAndSkillBehaviorGate()' \
    -resultBundlePath "$bundle" > "$log" 2>&1 || status=$?

if grep -Fq 'BEHAVIOR_GATE_UNAVAILABLE' "$log"; then
    printf '%s\n' '{"status":"unavailable","provider":"apple-on-device"}' | tee "$out/result.json"
    exit 69
fi

if [ "$status" -eq 0 ] &&
    /usr/bin/xcrun xcresulttool get test-results summary --path "$bundle" > "$out/summary.json" &&
    /usr/bin/python3 - "$out/summary.json" "$log" <<'PY'
import json
import pathlib
import re
import sys

summary = json.loads(pathlib.Path(sys.argv[1]).read_text())
log = pathlib.Path(sys.argv[2]).read_text()
passed = re.findall(r"(?m)^BEHAVIOR_GATE_CASE ([a-z0-9-]+) passed$", log)
assert len(passed) == len(set(passed)) == 2
assert summary["result"] == "Passed"
assert summary["totalTestCount"] == summary["passedTests"] == 1
assert summary["skippedTests"] == summary["failedTests"] == summary["expectedFailures"] == 0
PY
then
    printf '%s\n' '{"status":"passed","provider":"apple-on-device","casesPassed":2}' | tee "$out/result.json"
else
    printf '%s\n' '{"status":"failed","provider":"apple-on-device"}' | tee "$out/result.json"
    exit 1
fi
