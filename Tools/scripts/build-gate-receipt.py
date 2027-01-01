#!/usr/bin/env python3
"""Build the machine-readable gate receipt for STATUS.md.

Reads the fixed-path gate log/sentinel, the xcresult, the skip registry, the
coverage report, and the current GitHub Actions run state. Every number in the
receipt comes from one of those sources; nothing is hard-coded.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent


def die(message: str, code: int = 2) -> None:
    print(f"build-gate-receipt: {message}", file=sys.stderr)
    raise SystemExit(code)


def run(command: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
    return subprocess.run(command, capture_output=True, text=True, **kwargs)


def load_skip_report():
    path = SCRIPT_DIR / "skip-report.py"
    spec = importlib.util.spec_from_file_location("apex_skip_report", path)
    if spec is None or spec.loader is None:
        die(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(*args: str) -> str:
    return subprocess.check_output(
        ["git", "-C", str(REPO_ROOT), "-c", "core.fsmonitor=false", *args],
        text=True,
    ).strip()


def parse_gate_log(log_path: Path) -> dict[str, Any]:
    text = log_path.read_text(encoding="utf-8", errors="replace")
    result: dict[str, Any] = {"log": str(log_path)}
    match = re.search(r"^GATE START (\S+)$", text, flags=re.MULTILINE)
    result["started_at"] = match.group(1) if match else ""
    match = re.search(r"^GATE END (\S+)$", text, flags=re.MULTILINE)
    result["finished_at"] = match.group(1) if match else ""
    match = re.search(r"^make lint exit=(\d+)$", text, flags=re.MULTILINE)
    result["lint_exit"] = int(match.group(1)) if match else None
    match = re.search(r"^make test-deep exit=(\d+)$", text, flags=re.MULTILINE)
    result["test_deep_exit"] = int(match.group(1)) if match else None
    match = re.search(r"^GATE RESULT: (PASS|FAIL)$", text, flags=re.MULTILINE)
    result["gate_result"] = match.group(1) if match else ""
    return result


def read_sentinel(path: Path) -> tuple[int | None, str]:
    if not path.is_file():
        return None, ""
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not lines:
        return None, ""
    parts = lines[0].split()
    try:
        return int(parts[0]), parts[1] if len(parts) > 1 else ""
    except ValueError:
        return None, lines[0]


def xcresult_summary(xcresult: Path) -> dict[str, Any]:
    proc = run(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(xcresult)])
    if proc.returncode != 0:
        die(f"xcresulttool summary failed for {xcresult}: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    required = (
        "totalTestCount", "passedTests", "failedTests", "expectedFailures",
        "skippedTests", "result",
    )
    missing = [key for key in required if key not in data]
    if missing:
        die(f"xcresult summary missing keys: {', '.join(missing)}")
    return data


def observed_skips(xcresult: Path, registry: Path) -> tuple[list[dict[str, str]], list[str]]:
    sr = load_skip_report()
    tree = sr.xcresulttool_json(str(xcresult))
    nodes = tree.get("testNodes") or []
    if not nodes:
        die("xcresult has no test nodes")
    root_name = nodes[0].get("name") or ""
    all_tests: list[dict[str, Any]] = []
    sr.walk_all(nodes, root_name, all_tests)
    observed = [item for item in all_tests if item["kind"] in ("skip", "expected-failure")]

    _, entries = sr.load_registry(str(registry))
    by_id: dict[str, list[dict[str, Any]]] = {}
    for entry in entries:
        by_id.setdefault(entry.get("id"), []).append(entry)

    rows: list[dict[str, str]] = []
    problems: list[str] = []
    observed_ids = {(item["id"], item["kind"]) for item in observed}
    for item in observed:
        matches = [
            entry
            for entry in by_id.get(item["id"], [])
            if item["kind"] in (entry.get("kinds") or [])
        ]
        if not matches:
            problems.append(f"UNREGISTERED {item['kind']} {item['id']}")
            continue
        entry = matches[0]
        source_problem = sr.check_source_location(entry)
        if source_problem:
            problems.append(source_problem)
        rows.append(
            {
                "id": item["id"],
                "kind": item["kind"],
                "reason": entry.get("reason") or item.get("reason") or "(no reason recorded)",
                "source": f"{entry.get('file')}:{entry.get('line')}",
                "classification": entry.get("classification") or "unclassified",
            }
        )

    passing_ids = {item["id"] for item in all_tests if item["kind"] == "pass"}
    for entry in entries:
        entry_id = entry.get("id")
        kinds = entry.get("kinds") or []
        if any((entry_id, kind) in observed_ids for kind in kinds):
            continue
        if entry_id in passing_ids:
            continue
        problems.append(
            f"STALE registry entry {entry_id!r}: not observed as a skip/expected failure "
            "and not present as a passing test"
        )
    return rows, problems


def coverage_rows(xcresult: Path) -> list[dict[str, Any]]:
    proc = run([
        "xcrun", "xccov", "view", "--report", "--json", "--only-targets", str(xcresult),
    ])
    if proc.returncode != 0:
        die(f"xccov failed for {xcresult}: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    rows: list[dict[str, Any]] = []
    for item in data:
        rows.append(
            {
                "target": item.get("name", ""),
                "covered_lines": int(item.get("coveredLines", 0)),
                "executable_lines": int(item.get("executableLines", 0)),
                "line_coverage": float(item.get("lineCoverage", 0)),
            }
        )
    return rows


def gh_json(args: list[str]) -> dict[str, Any] | list[Any] | None:
    proc = run(["gh", *args])
    if proc.returncode != 0:
        return None
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None


def ci_state(head: str) -> dict[str, Any]:
    repo = "dboone323/ApexAgent"
    permissions = gh_json(["api", f"repos/{repo}/actions/permissions"])
    enabled = None
    if isinstance(permissions, dict):
        enabled = permissions.get("enabled")

    latest = gh_json([
        "run", "list", "--limit", "10",
        "--json", "databaseId,name,headSha,conclusion,status,createdAt",
    ])
    latest_run = "none"
    if isinstance(latest, list) and latest:
        item = latest[0]
        conclusion = item.get("conclusion") or "no conclusion"
        latest_run = (
            f"{item.get('name')} #{item.get('databaseId')} "
            f"{item.get('status', '')} on {str(item.get('headSha', ''))[:12]} "
            f"({conclusion})"
        )

    current_completed = "none"
    if isinstance(latest, list):
        for item in latest:
            if item.get("headSha") == head and item.get("conclusion") in (
                "success", "failure", "cancelled", "skipped", "neutral"
            ):
                current_completed = (
                    f"{item.get('name')} #{item.get('databaseId')} "
                    f"{item.get('conclusion')} on {str(item.get('headSha'))[:12]}"
                )
                break

    swift_runs = gh_json([
        "run", "list", "--workflow", "Swift CI", "--limit", "20",
        "--json", "databaseId,name,headSha,conclusion,status,createdAt",
    ])
    last_success = "none"
    if isinstance(swift_runs, list):
        for item in swift_runs:
            if item.get("conclusion") == "success":
                last_success = (
                    f"Swift CI run {item.get('databaseId')} on "
                    f"{str(item.get('headSha'))[:12]} at {item.get('createdAt')}"
                )
                break

    return {
        "state": "not-a-gate-signal",
        "actions_enabled_repo": enabled,
        "latest_run": latest_run,
        "current_main_completed_run": current_completed,
        "last_success": last_success,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lint-log", required=True)
    parser.add_argument("--test-log", required=True)
    parser.add_argument("--gate-log", required=True)
    parser.add_argument("--gate-done", required=True)
    parser.add_argument("--xcresult", required=True)
    parser.add_argument("--registry", default=str(SCRIPT_DIR / "known-skips.json"))
    parser.add_argument("--out", required=True)
    parser.add_argument("--head", default="")
    parser.add_argument("--branch", default="")
    parser.add_argument("--base-ref", default="origin/main")
    parser.add_argument("--receipt-path", default="")
    args = parser.parse_args()

    lint_log = Path(args.lint_log)
    test_log = Path(args.test_log)
    gate_log = Path(args.gate_log)
    gate_done = Path(args.gate_done)
    xcresult = Path(args.xcresult)
    registry = Path(args.registry)
    out = Path(args.out)

    for path in (lint_log, test_log, gate_log, registry):
        if not path.is_file():
            die(f"missing required input: {path}")
    if not xcresult.is_dir():
        die(f"xcresult bundle is not a directory: {xcresult}")

    head = args.head or git("rev-parse", "HEAD")
    branch = args.branch or git("rev-parse", "--abbrev-ref", "HEAD")
    base_head = git("rev-parse", "--verify", "origin/main^{commit}")
    status = git("status", "--porcelain")
    if status:
        die(f"worktree is not clean; coverage/status receipts require a clean tree:\n{status}")
    if args.head and head != args.head:
        die(f"HEAD moved: {head} != {args.head}")

    parsed = parse_gate_log(gate_log)
    sentinel_rc, sentinel_time = read_sentinel(gate_done)
    overall_exit = sentinel_rc
    if overall_exit is None:
        overall_exit = 0 if parsed.get("gate_result") == "PASS" else 1

    if parsed.get("lint_exit") is None or parsed.get("test_deep_exit") is None:
        die("gate log is missing make lint / make test-deep exit lines")
    if parsed.get("gate_result") and parsed["gate_result"] != "PASS":
        die(f"gate log says {parsed['gate_result']}; refusing to build a green receipt")
    if overall_exit != 0:
        die(f"gate sentinel exit is {overall_exit}; refusing to build a green receipt")

    summary = xcresult_summary(xcresult)
    total = int(summary["totalTestCount"])
    passed = int(summary["passedTests"])
    failed = int(summary["failedTests"])
    expected = int(summary["expectedFailures"])
    skipped = int(summary["skippedTests"])
    if total <= 0:
        die("xcresult totalTestCount is zero")
    if failed != 0 or expected != 0:
        die(f"gate result is not clean: failed={failed} expected={expected}")
    if summary["result"] != "Passed":
        die(f"xcresult result is {summary['result']!r}, not Passed")

    skips, skip_problems = observed_skips(xcresult, registry)
    if skip_problems:
        die("skip registry problems:\n  - " + "\n  - ".join(skip_problems))
    if len(skips) != skipped:
        die(f"skip count mismatch: registry rows={len(skips)} xcresult skipped={skipped}")

    coverage = coverage_rows(xcresult)
    ci = ci_state(head)

    receipt = {
        "schema": 1,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "receipt_path": str(out),
        "head": head,
        "branch": branch,
        "base_ref": args.base_ref,
        "base_head": base_head,
        "machine": f"{__import__('platform').node()} / "
                   f"{__import__('platform').system()} {__import__('platform').release()} "
                   f"/ {__import__('platform').machine()}",
        "worktree": str(REPO_ROOT),
        "lint_exit": parsed["lint_exit"],
        "test_deep_exit": parsed["test_deep_exit"],
        "overall_exit": overall_exit,
        "started_at": parsed.get("started_at", ""),
        "finished_at": parsed.get("finished_at", ""),
        "log": str(gate_log),
        "sentinel": str(gate_done),
        "gate_command": "make lint -> make test-deep",
        "tests": {
            "total": total,
            "passed": passed,
            "failed": failed,
            "expected_failures": expected,
            "skipped": skipped,
            "unexplained_skips": 0,
            "pass_rate": f"{passed * 100 // total}%",
        },
        "skips": skips,
        "coverage": coverage,
        "ci": ci,
        "skip_registry": {
            "ok": not skip_problems,
            "observed": len(skips),
            "skipped": skipped,
            "expected_failures": expected,
            "problems": skip_problems,
        },
    }

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    print(
        f"wrote {out}: head={head} total={total} passed={passed} failed={failed} "
        f"skipped={skipped} coverage_targets={len(coverage)}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())