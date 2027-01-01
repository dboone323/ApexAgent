# ApexAgent #329 — incremental audit gitleaks wiring

**Date:** 2027-01-01 (UTC) · **Brief:** `runs/hermes-329-wiring-brief-2027-01-01.md`
**Scope:** wire the merged gitleaks adapter (PR #371) into `AI-Workspace/scripts/incremental_audit.py`, establish checkpoints, prove live end-to-end, record results on #329.
**Status:** COMPLETE — wiring proven; docs/evidence PR bundle only, no app code, not merged; #329 remains OPEN.

## 1. What changed / what did not

**Changed (external workspace, not a git checkout):**
- `scripts/incremental_audit.py` — exit-2 scanner result mapped to `incomplete` (never `passed`), `incomplete` flag in scanner reports, `--scanner` help text.
- `scripts/329-gitleaks-adapter.sh` — new file-scoped gitleaks adapter with exit contract 0 / 27 / 2.
- `scripts/329-gitleaks.toml` — config extending gitleaks defaults (no custom rule).
- `runs/329-wiring/*` — proof driver, receipts, diff, scoped-scan evidence.

**Not changed:**
- `ApexAgent` app code: no commits, no branch switch, no worktree, no tests added/modified. The primary checkout was already clean on `fix/ollama-linux-211` at `3364ccf9`; it was left exactly as found. This PR adds docs/evidence reference copies only (see 9b).
- Any other repository, release, scheduler, or global config.
- #329 was not closed.

Because no app-code change was needed for the wiring slice, the brief's repo-change branch was not triggered for that slice. This PR bundle is docs-only: it carries the report, diff, and reference copies under `docs/329-wiring/` for review; the canonical executables remain `AI-Workspace/scripts/...`. No app code or behavior changes.

## 2. Pre-flight / repo verification

- `git ls-remote origin refs/heads/main` → `f23062aee53f70595c67645601f17a928f39444d`.
- Local `main` was stale at `2f1b1a2a`; the primary checkout is on `fix/ollama-linux-211` at `3364ccf9`, clean. No branch switch or checkout was made.
- Adapter present at `f23062a`: `ApexAgent/Models/ProcessRunner.swift:414` `GitleaksAdapter`, `:428` `scan(source:revision:)`. `git grep GitleaksAdapter f23062a` hits only the definition and tests — zero production call sites, as the brief states.
- PR #371: merged, head `c65502e5`, merge `f5c59269`, base `08f0f339`, 207 insertions / 0 deletions.
- Scoped gitleaks on the #329 change set `08f0f339..c65502e5`: **exit 0, 2 commits scanned, 0 findings** (`runs/329-wiring/scoped-329-gitleaks.json`). This slice adds no ApexAgent files, so that result remains applicable.
- Gate pre-check (`pgrep -x`): `gitleaks`, `swift`, `xcodebuild`, `swiftbuild`, `swift-test` — none running. One gate at a time; no repo gate was needed.

## 3. Tool read and the gap being closed

`incremental_audit.py` before this slice: 139 lines. Contract: `--repo`, `--name`, `--checkpoint-dir`, `--scanner` (shell command with `{files}`), `--scanner-version`, `--config` (hashed), `--establish-baseline`, `--seed`. It writes schema-2 checkpoints outside the repo; a checkpoint advances only on `passed`/`baseline passed` with a clean working tree. Before this slice it mapped any nonzero scanner exit to `failed`, including exit 2, and did not distinguish an incomplete scanner from a leak.

The prior #212 adapter (`reports/apexagent-campus-phase0-20261210/212-gitleaks-adapter.sh`) is the established convention: per-file loop, `--exit-code 27`, `--redact=100`, `--timeout`, path confinement. Its gap: no JSON shape validation and no watchdog, so exit 0 with an unrecognized/partial report could be a false clean, and a gitleaks internal timeout was not distinguished from a leak.

New adapter contract:

| Exit | Meaning | Runner result |
|---:|---|---|
| 0 | clean: every target scanned, valid JSON array, zero findings | `passed` |
| 27 | leaks: valid report with findings | `failed` |
| 2 | incomplete: timeout, non-regular/unreadable target, launcher failure, empty/unreadable report, or a report that is not a JSON array of objects with a non-empty `RuleID` | `incomplete` |

Implementation details: per-file `gitleaks dir` (no ambiguous multi-positional path handling), `--redact=100`, JSON report to a temp file, hard watchdog with detached fds, path confinement (rejects absolute/`..`/symlinks), and no secret values emitted (gitleaks stdout/stderr discarded). The runner change adds `scanner_result()` and records `scanner.incomplete`; exit 2 can no longer produce `passed`.

## 4. Checkpoint baselines

| Checkpoint | Repo / fixture | Baseline result | Checkpoint path | Baseline sha | Final sha / head |
|---|---|---|---|---:|---|
| `329-clean` | clean temp fixture (README, ok.txt) | `baseline passed` | `reports/audit-checkpoints/329-clean.json` | `e14edcde6433` | `d6337b0702e5` / `c76029440284` |
| `329-leak` | leak temp fixture (README, ok.txt; secret added later) | `baseline passed` | `reports/audit-checkpoints/329-leak.json` | `ce873301cb97` | `fa8edfd53829` / `2a7ac325d074` |
| `329-stub` | clean temp fixture, stub scanner clean-mode baseline (fault-path fixture only) | `baseline passed` | `reports/audit-checkpoints/329-stub.json` | `240216ec3127` | `0c3a098460f6` / `3184c67913b7` |

`329-stub` is explicitly a fault-path fixture, not a production baseline. The two real baselines (`329-clean`, `329-leak`) use the real adapter and real gitleaks.

## 5. Live end-to-end proof

All runs used the real runner (`scripts/incremental_audit.py`) and the wired scanner:

```
AD=/Users/danielstevens/AI-Workspace/scripts/329-gitleaks-adapter.sh
CFG=/Users/danielstevens/AI-Workspace/scripts/329-gitleaks.toml
G=/opt/homebrew/bin/gitleaks
SCANNER="$AD $G $CFG {files}"
VERSION="gitleaks 8.30.1 sha256:052d18829513f92eb683b63cd15b34d845f9a7adec761fe26cd462eb3c771422"
```

Receipts under `runs/329-wiring/*.json` record the exact command, exit, parsed report, and checkpoint SHA before/after.

| Case | Scanner | Exit | Result | Scanner exit | Incomplete | Checkpoint before → after |
|---|---|---:|---|---:|---|---|
| `clean-baseline` (`--establish-baseline`) | real | 0 | `baseline passed` | 0 | false | — → `e14edcde6433` |
| `clean-change` (add `notes.txt`) | real | 0 | `passed` | 0 | false | `e14edc…` → `be9db4cfdd42` |
| `clean-no-change` | real | 0 | `skipped; no committed or working-tree changes…` | — | — | `be9db4…` → `be9db4…` |
| `clean-incomplete-symlink` (add `link.txt` symlink) | real | 1 | `incomplete; scanner reported incomplete…` | 2 | true | `be9db4…` → `be9db4…` |
| `clean-recovery` (add `notes3.txt`) | real | 0 | `passed` | 0 | false | `be9db4…` → `d6337b0702e5` |
| `leak-baseline` (`--establish-baseline`) | real | 0 | `baseline passed` | 0 | false | — → `ce873301cb97` |
| `leak-detect` (commit `planted.txt` with synthetic `ghp_` token) | real | 1 | `failed` | 27 | false | `ce8733…` → `ce8733…` |
| `leak-recovery` (reset to baseline, add `recovered.txt`) | real | 0 | `passed` | 0 | false | `ce8733…` → `fa8edfd53829` |
| `stub-baseline` (`--establish-baseline`, stub clean mode) | stub | 0 | `baseline passed` | 0 | false | — → `240216ec3127` |
| `stub-runner-timeout` (swap stub to sleeper, add `notes4.txt`) | stub | 1 | `incomplete; scanner reported incomplete…` | 2 | true | `240216…` → `240216…` |
| `stub-runner-shape` (swap stub to bogus JSON, add `notes5.txt`) | stub | 1 | `incomplete; scanner reported incomplete…` | 2 | true | `240216…` → `240216…` |
| `stub-runner-recovery` (restore stub, add `notes6.txt`) | stub | 0 | `passed` | 0 | false | `240216…` → `0c3a098460f6` |

Direct adapter checks (real gitleaks unless labeled):

| Check | Exit | Meaning |
|---|---:|---|
| clean file, real gitleaks | 0 | clean |
| planted synthetic token, real gitleaks | 27 | leaks |
| hanging stub, budget 1s | 2 | timeout → incomplete |
| stub emitting `{"bogus":true}` | 2 | unrecognized shape → incomplete |
| stub emitting `[]` (control) | 0 | valid clean shape |

Direct gitleaks evidence on the planted file: exit 27, **1 finding**, `RuleID=github-pat`, `File=planted.txt`, `StartLine=1`, secret redacted (`***` / `[redacted]`). The runner then returned `failed` with scanner exit 27 and left the checkpoint unchanged.

No synthetic token appears in any receipt or in this report; the driver asserts this across all `*.json` receipts (`token_in_receipts: false`).

### Why the fault paths are tested twice

- **Adapter level (production code under test):** deterministic stubs for the external gitleaks process — a 30s sleeper and a bogus-JSON emitter — prove the real adapter returns 2 (incomplete), never 0. A valid-empty stub proves the control is 0.
- **Runner level:** a stub scanner with a clean-mode baseline, same scanner string, only the stub binary behavior swapped. Timeout and shape both return exit 2 → the runner reports `incomplete`, exit 1, and leaves the checkpoint SHA unchanged; restoring the clean stub and adding a commit returns `passed` and advances the checkpoint.
- **Real-scanner incomplete case:** the symlink change is rejected by the real adapter (exit 2), producing the same runner-level `incomplete`/unchanged-checkpoint result with the real scanner.

`gitleaks` has no deterministic hang or invalid-shape mode, so stubs are required for those two exact inputs. They are test doubles for the external scanner, not mocks of the production adapter; the adapter script under test is the real `329-gitleaks-adapter.sh`.

## 6. Clean pass and leak detection, specifically

- **Clean run passes:** baseline `329-clean` passed; a benign `notes.txt` commit produced `passed` (exit 0) and advanced the checkpoint; a no-change run correctly skipped without invoking the scanner. After the incomplete symlink run, a clean `notes3.txt` commit recovered to `passed` and advanced the checkpoint.
- **Leak is detected, not cleaned:** the committed synthetic token produced `failed` (exit 1) with scanner exit 27 and one `github-pat` finding; the checkpoint stayed at `ce873301cb97`. After resetting the fixture to the clean baseline and adding a benign file, the next run returned `passed` and advanced the checkpoint.
- **No false clean:** every incomplete/failed receipt has `checkpoint_sha_before == checkpoint_sha_after`; every passing receipt advances the checkpoint. The runner only writes a checkpoint for `passed`/`baseline passed` on a clean tree.

## 7. Diff shown

Full unified diff (runner modification + both new files) is `runs/329-wiring/wiring.diff` and is reproduced here:

```diff
=== diff: scripts/incremental_audit.py (before -> after) ===
--- runs/329-wiring/incremental_audit.py.before	2027-01-01 08:00:43
+++ scripts/incremental_audit.py	2027-01-01 08:01:09
@@ -36,6 +36,15 @@
     return hashlib.sha256(value.encode()).hexdigest()
 
 
+def scanner_result(exit_code: int) -> str:
+    """Map the adapter contract: 0 clean, 2 incomplete, any other nonzero failure."""
+    if exit_code == 0:
+        return "passed"
+    if exit_code == 2:
+        return "incomplete; scanner reported incomplete (timeout/unreadable/unrecognized report)"
+    return "failed"
+
+
 def redact_and_bound(value: str) -> tuple[str, bool]:
     lines = [SECRET.sub(r"\1[REDACTED]", line) for line in value.splitlines()]
     truncated = len(lines) > MAX_LINES
@@ -60,7 +69,7 @@
     parser.add_argument("--repo", required=True, type=Path)
     parser.add_argument("--name", required=True, help="Stable checkpoint name")
     parser.add_argument("--checkpoint-dir", type=Path, default=Path.home() / "AI-Workspace/reports/audit-checkpoints")
-    parser.add_argument("--scanner", help="Optional shell command; use {files} for shell-quoted changed paths")
+    parser.add_argument("--scanner", help="Optional shell command; use {files} for shell-quoted changed paths. Adapter exit 0 = clean, 2 = incomplete, other nonzero = failed")
     parser.add_argument("--scanner-version", default="unspecified")
     parser.add_argument("--config", type=Path, action="append", default=[])
     parser.add_argument("--seed", action="store_true", help="Record an explicitly unverified baseline (never a verified checkpoint)")
@@ -106,9 +115,15 @@
             result = subprocess.run(command, shell=True, cwd=repo, text=True, capture_output=True, check=False)
             after = git(repo, "status", "--porcelain=v1")
             unchanged = before == after == "" and git(repo, "rev-parse", "HEAD").strip() == head
-            report["scanner"] = {"exit_code": result.returncode, "output": "[suppressed to prevent credential disclosure]", "file_scoped": True}
+            report["scanner"] = {"exit_code": result.returncode, "incomplete": result.returncode == 2,
+                                 "output": "[suppressed to prevent credential disclosure]", "file_scoped": True}
             report["coverage"]["baseline_tracked_file_count"] = len(tracked)
-            report["result"] = "baseline passed" if result.returncode == 0 and unchanged and tracked else "incomplete; baseline failed, empty, or checkout changed"
+            if result.returncode == 0 and unchanged and tracked:
+                report["result"] = "baseline passed"
+            elif result.returncode == 2:
+                report["result"] = "incomplete; baseline incomplete (timeout/unreadable/unrecognized report)"
+            else:
+                report["result"] = "incomplete; baseline failed, empty, or checkout changed"
     elif args.seed:
         report["result"] = "incomplete; seed cannot establish verified coverage"
     elif not previous:
@@ -124,9 +139,10 @@
         command = args.scanner.replace("{files}", file_args)
         result = subprocess.run(command, shell=True, cwd=repo, text=True, capture_output=True, check=False)
         report["scanner"] = {"command": args.scanner, "exit_code": result.returncode,
+                             "incomplete": result.returncode == 2,
                              "output": "[suppressed to prevent credential disclosure]", "output_truncated": True,
                              "file_scoped": "{files}" in args.scanner}
-        report["result"] = "passed" if result.returncode == 0 else "failed"
+        report["result"] = scanner_result(result.returncode)
     # This wrapper cannot prove scanner coverage or verify a working-tree snapshot.
     # Never advance on a dirty tree, a failure, or an invalidated baseline.
     if report["result"] in ("passed", "baseline passed") and not working:

=== new file: scripts/329-gitleaks-adapter.sh ===
--- /dev/null	2027-01-01 08:20:47
+++ scripts/329-gitleaks-adapter.sh	2027-01-01 08:18:40
@@ -0,0 +1,101 @@
+#!/bin/sh
+# 329-gitleaks-adapter.sh — file-scoped gitleaks adapter for incremental_audit.py.
+#
+# Contract consumed by incremental_audit.py --scanner:
+#   0   clean: every target scanned, valid JSON report, zero findings
+#   27  leaks: at least one target produced a valid report with findings
+#   2   incomplete: timeout, unreadable/non-regular target, launcher failure,
+#       empty/unreadable report, or a report that is not a JSON array of
+#       objects with a non-empty RuleID
+#
+# Exit 2 is never treated as clean by the runner. gitleaks runs with
+# --redact=100 and its stdout/stderr are discarded, so secret values are not
+# emitted by the adapter.
+
+set -u
+
+scanner=${1-}
+config=${2-}
+shift 2 2>/dev/null || exit 2
+[ -n "$scanner" ] && [ -n "$config" ] || exit 2
+[ "$#" -gt 0 ] || exit 2
+
+budget=${GITLEAKS_ADAPTER_TIMEOUT:-30}
+case "$budget" in
+  ''|*[!0-9]*|0) exit 2 ;;
+esac
+
+tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/gitleaks-adapter.XXXXXX") || exit 2
+trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM
+
+validate_report() {
+  python3 - "$1" <<'PY'
+import json
+import sys
+
+try:
+    with open(sys.argv[1], encoding="utf-8") as fh:
+        data = json.load(fh)
+except Exception:
+    sys.exit(2)
+
+if not isinstance(data, list):
+    sys.exit(2)
+
+for item in data:
+    if not isinstance(item, dict):
+        sys.exit(2)
+    rule_id = item.get("RuleID")
+    if not isinstance(rule_id, str) or not rule_id:
+        sys.exit(2)
+
+sys.exit(27 if data else 0)
+PY
+}
+
+for target in "$@"; do
+  case "$target" in
+    /*|../*|*/../*|..) exit 2 ;;
+  esac
+  [ -f "./$target" ] && [ ! -L "./$target" ] || exit 2
+
+  report="$tmpdir/report.json"
+  : > "$report" || exit 2
+
+  # Per-file scanning keeps the adapter file-scoped; gitleaks does not define
+  # unambiguous multi-positional path behavior for `dir`.
+  "$scanner" dir --config "$config" --redact=100 --timeout "$budget" \
+    --exit-code 27 --no-banner --no-color -f json -r "$report" "./$target" \
+    >/dev/null 2>&1 &
+  pid=$!
+
+  # Hard watchdog: a hanging scanner is incomplete, never a false clean.
+  # fds are detached so a watchdog left behind cannot hold a caller's pipe open.
+  ( sleep "$budget"; kill -9 "$pid" 2>/dev/null ) >/dev/null 2>&1 &
+  watchdog=$!
+
+  wait "$pid"
+  rc=$?
+  kill "$watchdog" 2>/dev/null
+  wait "$watchdog" 2>/dev/null
+
+  # gitleaks: 0 = clean, 27 = leaks. Anything else is a launcher/internal failure.
+  if [ "$rc" -ne 0 ] && [ "$rc" -ne 27 ]; then
+    exit 2
+  fi
+
+  validate_report "$report"
+  shape=$?
+  if [ "$shape" -eq 2 ]; then
+    exit 2
+  fi
+  if [ "$shape" -eq 27 ]; then
+    exit 27
+  fi
+  if [ "$rc" -eq 27 ]; then
+    # gitleaks reported leaks but the JSON report was empty: inconsistent, not clean.
+    exit 2
+  fi
+done
+
+exit 0
\ No newline at end of file

=== new file: scripts/329-gitleaks.toml ===
--- /dev/null	2027-01-01 08:20:47
+++ scripts/329-gitleaks.toml	2027-01-01 08:00:59
@@ -0,0 +1,5 @@
+# Gitleaks configuration used by the #329 incremental-audit wiring.
+# Extends the gitleaks defaults; the live proof plants a synthetic github-pat
+# token that the default github-pat rule detects. No real credentials are used.
+[extend]
+useDefault = true
\ No newline at end of file
```

Checksums: runner before `e959c151313eea72a2520a10e9b70928c79b25654b74a702b7f7d109f8e122c5`; runner after `405aab218f6aeebb8620100b73e1615f7554f8a7adfaa11ac206561a31161cf0` (155 lines); adapter `0e4ab585ec6e041178aa84a999340350acb75b1d86b82c9e7b8577fdb9351448` (100 lines); config `afee8646eee566b0b772a9726b71a86ca8b4a0be8d4f8cb394a093906859975d`; gitleaks `8.30.1` / binary sha256 `052d18829513f92eb683b63cd15b34d845f9a7adec761fe26cd462eb3c771422`.

## 8. Constraints and non-goals

- Sequential execution on the main thread; no parallel subagents.
- No Ollama (Linux-only), no keychain access, no spend, no cloud calls.
- No mocks in production: the stubs are labeled test doubles for the external scanner, used only for the two deterministic fault inputs gitleaks cannot produce.
- No commits outside a repo: `AI-Workspace` is not a git checkout; nothing was committed. The `ApexAgent` repo was not committed, branched, worked, or pushed.
- Other repos untouched. No ApexAgent worktree, PR, merge, or test gate was needed because no repo change was made.
- #329 not closed; no merge performed.

## 9. Limitations / residual risks

- The runner-level timeout/shape cases use a stub scanner with a clean-mode baseline because gitleaks has no deterministic hang/invalid-shape mode. The stub checkpoint is not a production baseline; the real-scanner clean/leak/recovery cases are separate and real.
- The adapter has a 30s per-file budget (`GITLEAKS_ADAPTER_TIMEOUT`); the runner has no global timeout. A very large batch is bounded per file but not as a whole.
- The runner now classifies any adapter exit 2 as `incomplete`. A third-party scanner that uses 2 for a different failure will be labeled `incomplete` rather than `failed`; this is the safe direction (never `passed`) and is documented in `--help`.
- ApexAgent full-tree gitleaks still reports 17 pre-existing synthetic fixture findings outside the #329 change set; they were not introduced and are out of scope. The scoped #329 change set is 0 findings.
- Fixture repos live under the Hermes scratch directory and are disposable; the synthetic token is never written into receipts or this report.

## 9b. PR bundle (this PR)

This PR is a docs/evidence bundle against `main`, not a code change:

- `docs/329-wiring/329-wiring-report.md` — this report.
- `docs/329-wiring/wiring.diff` — full unified diff (runner modification + new adapter/config).
- `docs/329-wiring/reference/329-gitleaks-adapter.sh` — reference copy of the adapter.
- `docs/329-wiring/reference/329-gitleaks.toml` — reference copy of the config.

Canonical executable paths remain `AI-Workspace/scripts/incremental_audit.py`, `AI-Workspace/scripts/329-gitleaks-adapter.sh`, and `AI-Workspace/scripts/329-gitleaks.toml`; the PR copies are for review and are not wired into the app. No app code, no behavior change, no tests modified. The PR is not merged; #329 remains open.

Exact-head gate and scoped gitleaks results are recorded in the PR body.

## 10. Completion

**Completed:** wired the merged adapter into the external incremental runner with an explicit exit contract; established real baselines; proved clean pass, planted-secret detection, timeout/shape incomplete (never clean), checkpoint non-advance on failure, and recovery; recorded a scoped gitleaks pass on the #329 change set; made no app-code or other-repo changes; this PR adds docs/evidence reference copies only; left #329 open.

**Evidence:** `runs/329-wiring/run_proof.py`, `proof-run.out`, `*.json` receipts, `wiring.diff`, `scoped-329-gitleaks.json`, `incremental_audit.py.before`, checkpoints under `reports/audit-checkpoints/329-{clean,leak,stub}.json`.

**Not done:** no app code, no merge; this docs/evidence PR is against main and unmerged. #329 remains open for Daniel's tap.

**Issue record:** #329 comment `8283102543` posted 2027-01-01T14:23:44Z; issue state OPEN (2 comments).

**Timestamp:** 2027-01-01T14:24:00Z

Status: COMPLETE — wiring proven end-to-end; #329 remains OPEN; no merge.
