#!/usr/bin/env bash
# Check committed and local Swift changes. Git errors must never look like an empty diff.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

fail() { echo "❌ [lint] $*" >&2; exit 1; }
resolve() {
  git rev-parse --verify --end-of-options "$1^{commit}" || fail "Unavailable $2 revision: $1"
}

checkout=$(resolve HEAD checkout)
case "${LINT_EVENT-local}" in
  local)
    BASE_REF=${BASE_REF-origin/main}
    head=$checkout
    ;;
  push|pull_request)
    [[ ${BASE_REF-} =~ ^[0-9a-f]{40}$ && ${HEAD_REF-} =~ ^[0-9a-f]{40}$ ]] ||
      fail "Missing or invalid event base/head"
    head=$(resolve "$HEAD_REF" head)
    [[ "$checkout" == "${GITHUB_SHA-}" ]] || fail "Checkout differs from event SHA"
    if [[ "$LINT_EVENT" == push ]]; then
      [[ "$checkout" == "$head" ]] || fail "Push head differs from checkout"
    else
      # actions/checkout tests the synthetic PR merge. Keep that build contract.
      parents=$(git show -s --format=%P HEAD) || fail "Cannot read PR merge parents"
      [[ "$parents" == "$BASE_REF $head" ]] || fail "PR base/head differ from merge parents"
    fi
    ;;
  *) fail "Unsupported lint event" ;;
esac

base=$(resolve "$BASE_REF" base)
if [[ ${LINT_EVENT-local} != push ]]; then
  base=$(git merge-base "$base" "$head") || fail "Missing merge base for $BASE_REF and $head"
fi

# Read only after both comparisons and sorting succeed. Process substitution
# would hide a failing Git exit status from the loop.
paths=$(mktemp)
trap 'rm -f "$paths"' EXIT
{
  git diff -z --name-only --diff-filter=ACMRTUXB "$base" "$head" -- '*.swift' || exit 1
  if [[ ${LINT_EVENT-local} == pull_request ]]; then
    # Base-side renames can move a PR change in the actual merge checkout.
    git diff -z --name-only --diff-filter=ACMRTUXB "$BASE_REF" "$checkout" -- '*.swift' || exit 1
  fi
  git diff -z --name-only --diff-filter=ACMRTUXB HEAD -- '*.swift' || exit 1
} | LC_ALL=C sort -zu > "$paths" || fail "Cannot enumerate changed Swift files"

CHANGED_FILES=()
while IFS= read -r -d '' f; do
  if [ -f "$f" ]; then
    CHANGED_FILES+=("$f")
  fi
done < "$paths"

if [ "${#CHANGED_FILES[@]}" -eq 0 ]; then
  echo "✅ [lint] No changed .swift files relative to ${BASE_REF}."
  exit 0
fi

echo "🔎 [lint] Checking ${#CHANGED_FILES[@]} changed .swift file(s)..."

FAILED=0
for file in "${CHANGED_FILES[@]}"; do
  # 1. Check for git merge conflict markers
  if grep -nE '^(<<<<<<<|=======|>>>>>>>)' "$file"; then
    echo "❌ [lint] Merge conflict marker in $file"
    FAILED=1
  fi

  # 2. Check for leading tab indentation
  if grep -n $'^\t' "$file"; then
    echo "❌ [lint] Leading tab indentation in $file (use 4 spaces)"
    FAILED=1
  fi
done

# 3. Run swiftlint on changed files if installed
if command -v swiftlint >/dev/null 2>&1 && [ -f ".swiftlint.yml" ]; then
  swiftlint lint --quiet --config .swiftlint.yml "${CHANGED_FILES[@]}" || FAILED=1
fi

if [ "$FAILED" -ne 0 ]; then
  echo "❌ [lint] Diff-scoped Swift lint gate failed."
  exit 1
fi

echo "✅ [lint] All ${#CHANGED_FILES[@]} changed .swift file(s) passed lint checks."
