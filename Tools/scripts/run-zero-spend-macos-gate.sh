#!/bin/bash
# Run the unchanged ApexAgent macOS plan with cached, zero-spend runtime partitions.
set -euo pipefail
umask 077
if [[ $# != 6 && $# != 7 ]]; then
    echo "Usage: $0 RUN_NAME GATE_LOCK DERIVED_DATA NPM_CACHE EXACT_TREE ROSTER_JSON [--preflight-only]" >&2
    exit 64
fi
name=$1 lock=$2 warm=$3 cache=$4 tree=$5 roster=$6 mode=full
if [[ $# == 7 ]]; then
    [[ $7 == --preflight-only ]] || exit 64
    mode=preflight
fi
[[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$tree" =~ ^[0-9a-f]{40}$ ]] || exit 64
for absolute in "$lock" "$warm" "$cache" "$roster"; do
    [[ "$absolute" == /* ]] || { echo "Gate inputs must use absolute paths" >&2; exit 64; }
done
[[ "$(/usr/bin/uname -s)" == Darwin && "$(/usr/bin/uname -m)" == arm64 ]] || exit 69
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$root"
dev="$(/usr/bin/xcode-select -p)"
[[ -x "$dev/usr/bin/xcodebuild" && -x "$dev/usr/bin/xcresulttool" ]] || exit 69
export DEVELOPER_DIR="$dev"
x="$dev/usr/bin/xcodebuild"
xr="$dev/usr/bin/xcresulttool"
py="$(command -v python3)"
[[ "$py" == /* ]] || exit 69
export PATH="$(dirname "$py"):$dev/usr/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
g() { "$dev/usr/bin/git" -c core.fsmonitor=false "$@"; }
check_tree() {
    g diff --quiet
    test -z "$(g ls-files --others --exclude-standard)"
    test "$(g write-tree)" = "$tree"
}
idle() {
    # xcodebuild/xctest mean a build/test is running and must not overlap the
    # zero-spend measurement. Local Ollama is a local model only — zero spend per
    # Daniel's 2026-12-25 ruling — so it is allowed to run (not treated as spend).
    for cmd in xcodebuild xctest; do
        if /usr/bin/pgrep -x "$cmd"; then
            echo "Gate refused while $cmd is active." >&2
            return 75
        else
            test "$?" -eq 1 || return 75
        fi
    done
}

mkdir -p "$root/runs"
out="$root/runs/$name"
mkdir "$out"
log="$out/full.log"
lock_owned=false
finish() {
    rc=$?
    trap - EXIT
    if $lock_owned; then
        if ! rm -f "$lock/pid" "$lock/owner" || ! rmdir "$lock"; then
            echo "Gate finished but could not release its own lock." >&2
            [[ "$rc" != 0 ]] || rc=75
        fi
    fi
    printf '%s\n%s\n' "$rc" "$(date -u +%FT%TZ)" > "$log.done.tmp"
    mv "$log.done.tmp" "$log.done"
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec >"$log" 2>&1
echo "Gate mode=$mode tree=$tree owner=$(id -un) start=$(date -u +%FT%TZ)"
check_tree
idle
mkdir "$lock" || { echo 'Another gate holds the lock.' >&2; exit 75; }
lock_owned=true
printf '%s\n' "$$" > "$lock/pid"
printf '%s\n' "portable zero-spend gate $name tree=$tree" > "$lock/owner"
idle
[[ -d "$warm" && ! -L "$warm" && -d "$cache" && ! -L "$cache" ]]
avail="$(df -k "$out" "$warm" | awk 'NR>1 { if (n==0 || $4<n) n=$4 } END {print n}')"
[[ "$avail" =~ ^[0-9]+$ && "$avail" -ge 2150000 ]] || { echo 'Insufficient free space for the warm gate.'; exit 75; }
inputs=("$py" "$root/Tools/scripts/zero-spend-gate-inputs.py")
# Process-only: do not inherit API keys, npm authentication, or proxy configuration.
clean=(/usr/bin/env -i HOME="$HOME" USER="$(id -un)" TMPDIR="${TMPDIR:-/tmp}" PATH="$PATH"
       DEVELOPER_DIR="$dev" GIT_ALLOW_PROTOCOL=file GIT_CONFIG_NOSYSTEM=1
       GIT_CONFIG_GLOBAL=/dev/null npm_config_offline=true npm_config_cache="$cache"
       npm_config_userconfig=/dev/null npm_config_globalconfig=/dev/null
       APEX_ZERO_SPEND_KEYCHAIN_ALLOW="${APEX_ZERO_SPEND_KEYCHAIN_ALLOW:-}"
       APEX_MODEL_PROVIDER=appleOnDevice)
"${clean[@]}" "${inputs[@]}" cache "$warm" "$cache" "$roster" "$tree"
"${inputs[@]}" roster "$roster" "$out/expected-roster.json"
exclusions_cfg="Tools/scripts/zero-spend-default-exclusions.json"
EXCLUDED_SKIPS=()
EXCLUDED_VERIFY_ARG=()
if [[ "${APEX_ZERO_SPEND_INCLUDE_KEYCHAIN_EXCLUSIONS:-0}" != "1" ]]; then
    while IFS= read -r skip; do
        [[ -n "$skip" ]] && EXCLUDED_SKIPS+=("$skip")
    done < <("$py" Tools/scripts/zero-spend-gate-inputs.py exclusion-skips "$out/expected-roster.json" "$exclusions_cfg")
    EXCLUDED_VERIFY_ARG=(--excluded "$exclusions_cfg")
fi
"${inputs[@]}" profile "$out/runtime.sb" "$HOME"
[[ "$mode" == full ]] || { echo 'Real cache, roster, lock and sandbox preflight passed; no tests ran.'; exit 0; }

"$py" -B Tools/scripts/coverage_receipt.py begin "$out/ApexAgent-UnitTests.xcresult" "$out/expected-roster.json"
destination=platform=macOS,arch=arm64
build() {
    local plan="$1" tag="$2"
    "${clean[@]}" "$x" build-for-testing -project ApexAgent.xcodeproj -scheme ApexAgent \
        -testPlan "$plan" -destination "$destination" -derivedDataPath "$warm" \
        -clonedSourcePackagesDirPath "$warm/SourcePackages" -disableAutomaticPackageResolution \
        -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -scmProvider system \
        -jobs 1 -resultBundlePath "$out/$tag-build.xcresult"
    "$xr" get build-results --path "$out/$tag-build.xcresult" >"$out/$tag-build.json"
}
cached_plan() {
    local plan="$1" sdk
    sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
    local path="$warm/Build/Products/ApexAgent_${plan}_macosx${sdk}-arm64.xctestrun"
    test -s "$path"
    "${clean[@]}" "${inputs[@]}" validate-plan "$path" || return
    printf '%s\n' "$path"
}
signed_local() {
    local object entitlements
    for object in "$@"; do
        /usr/bin/codesign --verify --strict "$object"
        entitlements="$(/usr/bin/codesign --display --entitlements :- "$object" 2>/dev/null)"
        if grep -Fq 'com.apple.developer.private-cloud-compute' <<<"$entitlements"; then
            echo 'Unexpected hosted inference entitlement.' >&2; exit 65
        fi
    done
}
run_test() {
    local wall_seconds="$1"
    shift
    # Bound this exact process group even when testmanagerd never starts a session.
    "$py" "$root/Tools/scripts/zero-spend-gate-inputs.py" run "$wall_seconds" "$@"
}
unit="ApexAgent-UnitTests"
ui="ApexAgent-UITests"
products="$warm/Build/Products"
debug="$products/Debug"
agent="$dev/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
common=(-destination "$destination" -parallel-testing-enabled NO -collect-test-diagnostics never)
pub_search='ApexAgentTests/ApexAgentTests/testWebSearchToolDuckDuckGo()'
pub_registry='ApexAgentTests/MCPRegistryTests/testPublicRegistryReturnsTwoLivePagesWithoutFallback()'
seat='ApexAgentTests/SeatbeltEscapeTests'
ui_case='ApexAgentUITests/ApexAgentUITests/testGitHubConnectorOpensForSyntheticSpaceWithOptInRequired'

"${clean[@]}" /usr/bin/make lint
build "$unit" unit
unit_plan="$(cached_plan "$unit")"
signed_local "$agent" "$debug/ApexAgent.app" "$debug/ApexAgentTests.xctest" \
    "$debug/ApexAgentIntelligenceTests.xctest" "$debug/ApexAgentContainerTests.xctest"
private="$out/public-home"
mkdir -p "$private/gh" "$private/Library/Preferences"
# xctestrun uses paths relative to Products; this copy must stay next to the generated plan.
pub_plan="$products/portable-public-$(/usr/bin/uuidgen).xctestrun"
"${inputs[@]}" public-plan "$unit_plan" "$pub_plan" "$private"
cp "$pub_plan" "$out/public-plan.xctestrun"
"${inputs[@]}" profile "$out/runtime.sb" "$HOME"
run_test 900 "${clean[@]}" TEST_RUNNER_APEX_MODEL_PROVIDER=appleOnDevice \
    TEST_RUNNER_npm_config_offline=true TEST_RUNNER_npm_config_cache="$cache" \
    TEST_RUNNER_npm_config_logs_max=0 TEST_RUNNER_GH_PROMPT_DISABLED=1 \
    /usr/bin/sandbox-exec -f "$out/runtime.sb" "$x" test-without-building -xctestrun "$unit_plan" \
    "${common[@]}" -resultBundlePath "$out/ordinary.xcresult" \
    "-skip-testing:$pub_search" "-skip-testing:$pub_registry" "-skip-testing:$seat" \
    "${EXCLUDED_SKIPS[@]+"${EXCLUDED_SKIPS[@]}"}"
run_test 120 "${clean[@]}" "$x" test-without-building -xctestrun "$unit_plan" \
    "${common[@]}" -resultBundlePath "$out/seatbelt.xcresult" "-only-testing:$seat"
run_test 120 "${clean[@]}" "$x" test-without-building -xctestrun "$pub_plan" \
    "${common[@]}" -resultBundlePath "$out/public.xcresult" \
    "-only-testing:$pub_search" "-only-testing:$pub_registry"

merged="$out/ApexAgent-UnitTests.xcresult"
"$xr" merge --output-path "$merged" "$out/ordinary.xcresult" "$out/seatbelt.xcresult" "$out/public.xcresult"
"$py" Tools/scripts/verify-zero-spend-receipt.py --expected-roster "$out/expected-roster.json" \
    --ordinary "$out/ordinary.xcresult" --seatbelt "$out/seatbelt.xcresult" \
    --public "$out/public.xcresult" --merged "$merged" \
    "${EXCLUDED_VERIFY_ARG[@]+"${EXCLUDED_VERIFY_ARG[@]}"}"
"$xr" get test-results summary --path "$merged" >"$out/unit-summary.json"
"${inputs[@]}" summary unit "$out/unit-summary.json" "$out/unit-build.json"
./Tools/scripts/xcresult-report.sh "$merged" --strict
check_tree
"$py" -B Tools/scripts/coverage_receipt.py finish "$merged"

if /usr/bin/pgrep -x ApexAgent; then echo 'Refusing UI test alongside the owner application.'; exit 75; fi
build "$ui" ui
ui_plan="$(cached_plan "$ui")"
signed_local "$agent" "$debug/ApexAgent.app" "$debug/ApexAgentUITests-Runner.app"
# Xcode's native launch supplies its required XCTest framework search paths.
# This explicit UI case opens a disconnected synthetic Space; it never authorizes,
# talks to GitHub, or sends a model prompt. The launcher still scrubs credentials.
run_test 180 "${clean[@]}" /usr/bin/caffeinate -di \
    "$x" test-without-building -xctestrun "$ui_plan" "${common[@]}" \
    -resultBundlePath "$out/ui.xcresult" "-only-testing:$ui_case"
"$xr" get test-results summary --path "$out/ui.xcresult" >"$out/ui-summary.json"
"$xr" get test-results tests --path "$out/ui.xcresult" >"$out/ui-tests.json"
grep -Fq 'testGitHubConnectorOpensForSyntheticSpaceWithOptInRequired' "$out/ui-tests.json"
"${inputs[@]}" summary ui "$out/ui-summary.json" "$out/ui-build.json"
check_tree
echo "Verified canonical zero-spend run and isolated native UI test on tree $tree."
