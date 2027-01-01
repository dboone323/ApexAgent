#!/usr/bin/env python3
"""Fail-first tests for the STATUS.md drift checker.

The test builds a real receipt and a real generated STATUS.md, then proves the
checker rejects: a stale HEAD, a stale total, a stale skip reason, a stale
passed count, a reintroduced test count in a guard doc, and a CI pass claim. It
also proves the clean case passes. Run with:

    python3 Tools/scripts/test-status-doc-check.py
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CHECKER = ROOT / "Tools" / "scripts" / "status-doc.py"

HEAD = "a" * 40
BASE_HEAD = "b" * 40
SKIP_ID = "ApexAgentTests/FooTests/test_bar"
SKIP_REASON = "Requires a dedicated live lane"
NEW_REASON = "Different live-lane reason"

RECEIPT = {
    "schema": 1,
    "generated_at": "2026-12-31T20:00:00Z",
    "receipt_path": "runs/368-gate-receipt.json",
    "head": HEAD,
    "branch": "fix/test-status",
    "base_ref": "origin/main",
    "base_head": BASE_HEAD,
    "machine": "test-machine",
    "worktree": "/tmp/apex-status-test",
    "lint_exit": 0,
    "test_deep_exit": 0,
    "overall_exit": 0,
    "started_at": "2026-12-31T19:00:00Z",
    "finished_at": "2026-12-31T19:15:00Z",
    "log": "runs/368-gate.log",
    "sentinel": "runs/368-gate.log.done",
    "gate_command": "make lint -> make test-deep",
    "tests": {
        "total": 10,
        "passed": 9,
        "failed": 0,
        "expected_failures": 0,
        "skipped": 1,
        "unexplained_skips": 0,
        "pass_rate": "90%",
    },
    "skips": [
        {
            "id": SKIP_ID,
            "kind": "skip",
            "reason": SKIP_REASON,
            "source": "ApexAgentTests/FooTests.swift:12",
            "classification": "accepted-by-design",
        }
    ],
    "coverage": [
        {
            "target": "Core.framework",
            "covered_lines": 3,
            "executable_lines": 4,
            "line_coverage": 0.75,
        }
    ],
    "ci": {
        "state": "not-a-gate-signal",
        "actions_enabled_repo": True,
        "latest_run": "CodeQL #1 queued on aaaa (no conclusion)",
        "current_main_completed_run": "none",
        "last_success": "Swift CI run 2 on bbbb at 2026-12-01T00:00:00Z",
    },
}


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def initialize_guards(directory: Path) -> list[Path]:
    docs = {
        "README.md": "# Readme\n\nCurrent status: [STATUS.md](STATUS.md).\n",
        "TASK_MANIFEST.md": "# Manifest\n\nCurrent status: [STATUS.md](STATUS.md).\n",
        "NEXT_STEPS.md": "# Next steps\n\nCurrent status: [STATUS.md](STATUS.md).\n",
        "AGENTS.md": "# Agents\n\nCurrent status: [STATUS.md](STATUS.md).\n",
    }
    paths = []
    for name, text in docs.items():
        path = directory / name
        write(path, text)
        paths.append(path)
    return paths


def guard_paths(directory: Path) -> list[Path]:
    return [directory / name for name in (
        "README.md", "TASK_MANIFEST.md", "NEXT_STEPS.md", "AGENTS.md"
    )]


def run_check(directory: Path, doc: Path, receipt: Path, guards: list[Path]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            str(CHECKER),
            "check",
            "--doc",
            str(doc),
            "--receipt",
            str(receipt),
            "--guard-docs",
            *[str(path) for path in guards],
        ],
        capture_output=True,
        text=True,
    )


def run_guard(guards: list[Path]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            str(CHECKER),
            "guard",
            "--docs",
            *[str(path) for path in guards],
        ],
        capture_output=True,
        text=True,
    )


def regenerate(receipt_path: Path, doc_path: Path) -> None:
    result = subprocess.run(
        [sys.executable, str(CHECKER), "generate",
         "--receipt", str(receipt_path), "--out", str(doc_path)],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f"generate failed: {result.stderr}")


def main() -> int:
    failures = 0

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        receipt_path = root / "receipt.json"
        receipt_path.write_text(json.dumps(RECEIPT, indent=2), encoding="utf-8")
        doc_path = root / "STATUS.md"
        guards = initialize_guards(root)
        regenerate(receipt_path, doc_path)

        # Clean case.
        result = run_check(root, doc_path, receipt_path, guards)
        if result.returncode == 0:
            print("PASS clean case")
        else:
            print(f"FAIL clean case:\n{result.stderr}")
            failures += 1

        def check_expect(label: str, mutate, needle: str) -> None:
            nonlocal failures
            regenerate(receipt_path, doc_path)
            mutate(doc_path.read_text(encoding="utf-8"))
            write(doc_path, doc_path.read_text(encoding="utf-8"))
            result = run_check(root, doc_path, receipt_path, guards)
            if result.returncode == 1 and needle in result.stderr:
                print(f"PASS {label} rejected")
            else:
                print(f"FAIL {label} was not rejected:\n{result.stderr}")
                failures += 1

        def stale_head(text: str) -> None:
            write(doc_path, text.replace(HEAD, "c" * 40))

        def stale_total(text: str) -> None:
            write(doc_path, text.replace('"total": 10', '"total": 11')
                  .replace("| Total | 10 |", "| Total | 11 |"))

        def stale_passed(text: str) -> None:
            write(doc_path, text.replace('"passed": 9', '"passed": 8')
                  .replace("| Passed | 9 |", "| Passed | 8 |"))

        def stale_reason(text: str) -> None:
            write(doc_path, text.replace(SKIP_REASON, NEW_REASON))

        check_expect("stale HEAD", stale_head, "HEAD SHA")
        check_expect("stale total", stale_total, "tests.total")
        check_expect("stale skip reason", stale_reason, "reason")
        check_expect("stale passed count", stale_passed, "tests.passed")

        # Guard: reintroduced test count in README.
        def stale_readme(text: str) -> None:
            write(doc_path, text)
            readme = root / "README.md"
            write(readme, readme.read_text(encoding="utf-8")
                  + "\nCurrent inventory: 272 test files · 1543 @Test functions · 44 XCTestCase classes.\n")

        regenerate(receipt_path, doc_path)
        stale_readme(doc_path.read_text(encoding="utf-8"))
        result = run_guard(guards)
        if result.returncode == 1 and ("@Test count" in result.stderr or "test-file count" in result.stderr):
            print("PASS guard rejected stale README counts")
        else:
            print(f"FAIL guard did not reject stale README counts:\n{result.stderr}")
            failures += 1

        # Guard: CI pass claim in AGENTS.
        def ci_claim(text: str) -> None:
            write(doc_path, text)
            agents = root / "AGENTS.md"
            write(agents, "# Agents\n\nCurrent status: [STATUS.md](STATUS.md).\n\nSwift CI passes on main.\n")

        regenerate(receipt_path, doc_path)
        ci_claim(doc_path.read_text(encoding="utf-8"))
        result = run_guard(guards)
        if result.returncode == 1 and "CI pass claim" in result.stderr:
            print("PASS guard rejected CI pass claim")
        else:
            print(f"FAIL guard did not reject CI pass claim:\n{result.stderr}")
            failures += 1

        # Guard: clean docs pass.
        initialize_guards(root)
        regenerate(receipt_path, doc_path)
        result = run_guard(guards)
        if result.returncode == 0:
            print("PASS guard accepts clean docs")
        else:
            print(f"FAIL guard rejected clean docs:\n{result.stderr}")
            failures += 1

    if failures:
        print(f"\n{failures} test failure(s)")
        return 1
    print("\nAll STATUS drift-check tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())