#!/usr/bin/env python3
"""Generate and check the ApexAgent current-status document.

STATUS.md is generated, never hand-edited. This tool has two jobs:

  generate  write STATUS.md from a gate receipt (JSON) produced by
            Tools/scripts/build-gate-receipt.py after a real gate run.
  check     compare every fact in STATUS.md (machine-readable JSON block and
            the human tables) against the receipt, and guard the other status
            docs against reintroduced counts/CI claims.

Exit codes: 0 pass, 1 drift/guard failure, 2 usage/parse error.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

START = "<!-- status-facts:start -->"
END = "<!-- status-facts:end -->"

# Human table label -> receipt path (dot-separated).
FACT_LABELS: dict[str, str] = {
    "HEAD SHA": "head",
    "Branch": "branch",
    "Base ref": "base_ref",
    "Base head": "base_head",
    "Machine": "machine",
    "Worktree": "worktree",
    "make lint exit": "lint_exit",
    "make test-deep exit": "test_deep_exit",
    "Overall gate exit": "overall_exit",
    "Started (UTC)": "started_at",
    "Finished (UTC)": "finished_at",
    "Log": "log",
    "Sentinel": "sentinel",
    "Gate command": "gate_command",
    "Total": "tests.total",
    "Passed": "tests.passed",
    "Failed": "tests.failed",
    "Expected failures": "tests.expected_failures",
    "Skipped": "tests.skipped",
    "Unexplained skips": "tests.unexplained_skips",
    "Pass rate": "tests.pass_rate",
    "CI state": "ci.state",
    "Actions API enabled (repo)": "ci.actions_enabled_repo",
    "Latest CI run": "ci.latest_run",
    "Current main completed run": "ci.current_main_completed_run",
    "Last completed Swift CI success": "ci.last_success",
}

CI_LABELS: dict[str, str] = {
    "CI state": "state",
    "Actions API enabled (repo)": "actions_enabled_repo",
    "Latest CI run": "latest_run",
    "Current main completed run": "current_main_completed_run",
    "Last completed Swift CI success": "last_success",
}


def die(message: str, code: int = 2) -> None:
    print(f"status-doc: {message}", file=sys.stderr)
    raise SystemExit(code)


def load_json(path: str | Path) -> dict[str, Any]:
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        die(f"no such file: {path}")
    except json.JSONDecodeError as exc:
        die(f"invalid JSON in {path}: {exc}")
    if not isinstance(data, dict):
        die(f"{path}: top-level JSON value must be an object")
    return data


def extract_json_block(doc: str) -> dict[str, Any]:
    start = doc.find(START)
    end = doc.find(END)
    if start < 0 or end < 0 or end <= start:
        die("STATUS.md is missing the status-facts JSON block")
    raw = doc[start + len(START) : end].strip()
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        die(f"status-facts block is not valid JSON: {exc}")
    if not isinstance(data, dict):
        die("status-facts block must be a JSON object")
    return data


def split_row(line: str) -> list[str] | None:
    stripped = line.strip()
    if not stripped.startswith("|"):
        return None
    # A separator row like | --- | --- | is not a data row.
    cells = [cell.strip() for cell in stripped.strip("|").split("|")]
    if all(re.fullmatch(r":?-{3,}:?", cell) for cell in cells):
        return None
    return cells


def parse_tables(doc: str) -> list[list[str]]:
    rows: list[list[str]] = []
    for line in doc.splitlines():
        cells = split_row(line)
        if cells is not None:
            rows.append(cells)
    return rows


def clean_value(value: str) -> str:
    return value.strip().strip("`").strip()


def parse_fact_rows(doc: str) -> dict[str, str]:
    facts: dict[str, str] = {}
    for cells in parse_tables(doc):
        if len(cells) < 2:
            continue
        label = clean_value(cells[0])
        if label in FACT_LABELS and label not in facts:
            facts[label] = clean_value("|".join(cells[1:]))
    all_rows = parse_tables(doc)
    duplicates = [
        label
        for label in FACT_LABELS
        if sum(1 for cells in all_rows if cells and clean_value(cells[0]) == label) > 1
    ]
    if duplicates:
        die("duplicate fact rows in STATUS.md: " + ", ".join(duplicates))
    return facts


def parse_skip_rows(doc: str) -> list[dict[str, str]]:
    skips: list[dict[str, str]] = []
    for cells in parse_tables(doc):
        if len(cells) < 5:
            continue
        if clean_value(cells[0]) == "Test" and clean_value(cells[1]) == "Kind":
            continue  # header
        if clean_value(cells[0]) in {"Test", "---"}:
            continue
        # Only treat rows under the skip table: require the last two columns
        # to look like a source location and a classification.
        if not re.fullmatch(r"`?[^`*]+:\d+`?", cells[3].strip()):
            continue
        skips.append(
            {
                "id": clean_value(cells[0]).strip("`"),
                "kind": clean_value(cells[1]),
                "reason": clean_value(cells[2]),
                "source": clean_value(cells[3]).strip("`"),
                "classification": clean_value(cells[4]),
            }
        )
    return skips


def parse_coverage_rows(doc: str) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for cells in parse_tables(doc):
        if len(cells) < 4:
            continue
        if clean_value(cells[0]) == "Target" and clean_value(cells[1]) == "Covered lines":
            continue
        if clean_value(cells[0]) in {"Target", "---"}:
            continue
        try:
            rows.append(
                {
                    "target": clean_value(cells[0]),
                    "covered_lines": int(cells[1].replace(",", "")),
                    "executable_lines": int(cells[2].replace(",", "")),
                    # The table renders a percentage; normalize to the receipt's fraction.
                    "line_coverage": float(cells[3].rstrip("%")) / 100.0,
                }
            )
        except ValueError:
            continue
    return rows


def dig(data: dict[str, Any], path: str) -> Any:
    current: Any = data
    for part in path.split("."):
        if not isinstance(current, dict) or part not in current:
            return None
        current = current[part]
    return current


def normalize(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(value)
    return str(value).strip()


def compare_receipt(
    receipt: dict[str, Any], doc_json: dict[str, Any], facts: dict[str, str],
    skips: list[dict[str, str]], coverage: list[dict[str, Any]],
) -> list[str]:
    problems: list[str] = []

    def expect(label: str, actual: Any, expected: Any) -> None:
        if normalize(actual) != normalize(expected):
            problems.append(f"{label}: doc says {normalize(actual)!r}, gate receipt says {normalize(expected)!r}")

    # JSON block vs receipt (substantive facts; generated_at is allowed to be
    # older when the gate facts still match).
    for label, path in FACT_LABELS.items():
        if path.startswith("tests.") or path.startswith("ci."):
            continue
        expect(f"JSON {label}", dig(doc_json, path), dig(receipt, path))

    # Human fact table vs JSON block (catches a prose-only edit).
    for label, path in FACT_LABELS.items():
        if label not in facts:
            problems.append(f"STATUS.md is missing the fact row {label!r}")
            continue
        expect(f"table {label}", facts[label], dig(doc_json, path))

    # Tests.
    for key in ("total", "passed", "failed", "expected_failures", "skipped",
                "unexplained_skips", "pass_rate"):
        expect(f"tests.{key}", dig(doc_json, f"tests.{key}"), dig(receipt, f"tests.{key}"))

    # Skips: exact set, including reason/source/classification.
    receipt_skips = receipt.get("skips") or []
    doc_skips = skips
    if len(doc_skips) != len(receipt_skips):
        problems.append(
            f"skip count: doc has {len(doc_skips)}, gate receipt has {len(receipt_skips)}"
        )
    receipt_by_id = {item.get("id"): item for item in receipt_skips}
    doc_by_id = {item.get("id"): item for item in doc_skips}
    for test_id in sorted(set(receipt_by_id) | set(doc_by_id)):
        if test_id not in receipt_by_id:
            problems.append(f"skip not in gate receipt: {test_id}")
            continue
        if test_id not in doc_by_id:
            problems.append(f"skip missing from STATUS.md: {test_id}")
            continue
        for field in ("kind", "reason", "source", "classification"):
            if normalize(doc_by_id[test_id].get(field)) != normalize(receipt_by_id[test_id].get(field)):
                problems.append(
                    f"skip {test_id} {field}: doc says {normalize(doc_by_id[test_id].get(field))!r}, "
                    f"receipt says {normalize(receipt_by_id[test_id].get(field))!r}"
                )

    # Coverage: exact by target.
    receipt_cov = {item.get("target"): item for item in (receipt.get("coverage") or [])}
    doc_cov = {item.get("target"): item for item in coverage}
    if set(receipt_cov) != set(doc_cov):
        problems.append(
            "coverage targets differ: doc="
            + ", ".join(sorted(doc_cov))
            + " receipt="
            + ", ".join(sorted(receipt_cov))
        )
    for target in sorted(set(receipt_cov) & set(doc_cov)):
        for field in ("covered_lines", "executable_lines", "line_coverage"):
            expected = receipt_cov[target].get(field)
            actual = doc_cov[target].get(field)
            if isinstance(expected, float) or isinstance(actual, float):
                try:
                    if abs(float(expected) - float(actual)) > 0.0001:
                        problems.append(f"coverage {target} {field}: doc {actual}, receipt {expected}")
                except (TypeError, ValueError):
                    problems.append(f"coverage {target} {field}: non-numeric doc/receipt")
            elif normalize(actual) != normalize(expected):
                problems.append(f"coverage {target} {field}: doc {actual!r}, receipt {expected!r}")

    return problems


FORBIDDEN_STATUS_CLAIMS = [
    (r"\b\d[\d,]*\s+test\s+files?\b", "test-file count"),
    (r"\b\d[\d,]*\s*(?:`[^`\n]*`\s*)?@Test\b", "@Test count"),
    (r"\b\d[\d,]*\s*(?:`[^`\n]*`\s*)?XCTestCase\s+classes?\b", "XCTestCase class count"),
    (r"\bzero(?:\s+skipped)?\s+tests?\b", "zero-skipped claim"),
    (r"\bP0\b[^\n]*(?:un-hang|hanging\s+ApexAgentTests)", "outstanding P0 blocker"),
    (r"Swift CI[^\n]*(?:passes?|passing|green)[^\n]*main", "CI pass claim on main"),
    (r"\b(?:1543|669|591|272)\b", "legacy test-total"),
    (r"\b(?:103|85)\s+files\b", "legacy file count"),
]


def guard_docs(paths: list[str]) -> list[str]:
    problems: list[str] = []
    for raw in paths:
        path = Path(raw)
        if not path.is_file():
            problems.append(f"missing guard doc: {raw}")
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if "STATUS.md" not in text:
            problems.append(f"{raw}: does not point to STATUS.md")
        for pattern, reason in FORBIDDEN_STATUS_CLAIMS:
            for match in re.finditer(pattern, text, flags=re.IGNORECASE):
                line = text.count("\n", 0, match.start()) + 1
                problems.append(
                    f"{raw}:{line}: reintroduced {reason}: {match.group(0)!r}"
                )
    return problems


def cmd_generate(args: argparse.Namespace) -> int:
    receipt = load_json(args.receipt)
    required = (
        "head", "branch", "base_ref", "base_head", "machine", "worktree",
        "lint_exit", "test_deep_exit", "overall_exit", "started_at", "finished_at",
        "log", "sentinel", "gate_command", "tests", "skips", "coverage", "ci",
    )
    missing = [key for key in required if key not in receipt]
    if missing:
        die(f"receipt missing keys: {', '.join(missing)}")

    tests = receipt["tests"]
    skips = receipt.get("skips") or []
    coverage = receipt.get("coverage") or []
    ci = receipt["ci"]

    facts_json = {key: receipt[key] for key in required}
    # Keep the JSON block exactly the receipt's substantive schema.
    doc_json = {
        "schema": 1,
        "generated_at": receipt.get("generated_at", ""),
        "head": receipt["head"],
        "branch": receipt["branch"],
        "base_ref": receipt["base_ref"],
        "base_head": receipt["base_head"],
        "machine": receipt["machine"],
        "worktree": receipt["worktree"],
        "lint_exit": receipt["lint_exit"],
        "test_deep_exit": receipt["test_deep_exit"],
        "overall_exit": receipt["overall_exit"],
        "started_at": receipt["started_at"],
        "finished_at": receipt["finished_at"],
        "log": receipt["log"],
        "sentinel": receipt["sentinel"],
        "gate_command": receipt["gate_command"],
        "tests": tests,
        "skips": skips,
        "coverage": coverage,
        "ci": ci,
    }

    lines: list[str] = []
    lines.append("# ApexAgent — Current Status (generated)")
    lines.append("")
    lines.append(
        "> Generated by `Tools/scripts/status-doc.py generate` from the gate receipt "
        f"`{receipt.get('receipt_path', 'runs/368-gate-receipt.json')}` on "
        f"{receipt.get('generated_at', 'unknown')}. Do not edit by hand. Regenerate after a "
        "gate run; `Tools/scripts/status-doc.py check` fails if any fact drifts."
    )
    lines.append("")
    lines.append(START)
    lines.append(json.dumps(doc_json, indent=2, sort_keys=False))
    lines.append(END)
    lines.append("")
    lines.append("## Gate facts")
    lines.append("")
    lines.append("| Field | Value |")
    lines.append("| :-- | :-- |")
    lines.append(f"| HEAD SHA | `{receipt['head']}` |")
    lines.append(f"| Branch | `{receipt['branch']}` |")
    lines.append(f"| Base ref | `{receipt['base_ref']}` |")
    lines.append(f"| Base head | `{receipt['base_head']}` |")
    lines.append(f"| Machine | {receipt['machine']} |")
    lines.append(f"| Worktree | `{receipt['worktree']}` |")
    lines.append(f"| make lint exit | {receipt['lint_exit']} |")
    lines.append(f"| make test-deep exit | {receipt['test_deep_exit']} |")
    lines.append(f"| Overall gate exit | {receipt['overall_exit']} |")
    lines.append(f"| Started (UTC) | {receipt['started_at']} |")
    lines.append(f"| Finished (UTC) | {receipt['finished_at']} |")
    lines.append(f"| Log | `{receipt['log']}` |")
    lines.append(f"| Sentinel | `{receipt['sentinel']}` |")
    lines.append(f"| Gate command | {receipt['gate_command']} |")
    lines.append("")
    lines.append("## Tests")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("| :-- | :-- |")
    lines.append(f"| Total | {tests['total']} |")
    lines.append(f"| Passed | {tests['passed']} |")
    lines.append(f"| Failed | {tests['failed']} |")
    lines.append(f"| Expected failures | {tests['expected_failures']} |")
    lines.append(f"| Skipped | {tests['skipped']} |")
    lines.append(f"| Unexplained skips | {tests['unexplained_skips']} |")
    lines.append(f"| Pass rate | {tests['pass_rate']} |")
    lines.append("")
    lines.append("## Skipped / expected-failing tests")
    lines.append("")
    lines.append(
        "Every skip/expected failure is enumerated from the xcresult and matched to "
        "`Tools/scripts/known-skips.json` by the canonical `skips` gate phase. "
        "Registry entries that ran and passed on this machine are not listed here."
    )
    lines.append("")
    lines.append("| Test | Kind | Reason | Source | Classification |")
    lines.append("| :-- | :-- | :-- | :-- | :-- |")
    if skips:
        for item in skips:
            lines.append(
                f"| `{item['id']}` | {item['kind']} | {item['reason']} | "
                f"`{item['source']}` | {item['classification']} |"
            )
    else:
        lines.append("| — | — | No skips or expected failures in this run. | — | — |")
    lines.append("")
    lines.append("## Coverage")
    lines.append("")
    lines.append("| Target | Covered lines | Executable lines | Line coverage |")
    lines.append("| :-- | --: | --: | --: |")
    if coverage:
        for item in coverage:
            lines.append(
                f"| {item['target']} | {item['covered_lines']:,} | "
                f"{item['executable_lines']:,} | {item['line_coverage'] * 100:.2f}% |"
            )
    else:
        lines.append("| — | — | — | — |")
    lines.append("")
    lines.append("## CI / workflow state")
    lines.append("")
    lines.append(
        "GitHub Actions is not a gate signal for this account. The dispatch record states "
        "the account Actions is disabled (since 2026-12-11); the repo API reports enabled, "
        "and observed runs are queued with no conclusion. A queued run is neither green nor "
        "red, and the current head has no completed CI run. The exact-head local gate above "
        "is the gate signal. See `runs/368-status-doc-report.md` for the observed run IDs."
    )
    lines.append("")
    lines.append("| CI fact | Value |")
    lines.append("| :-- | :-- |")
    lines.append(f"| CI state | {ci['state']} |")
    lines.append(f"| Actions API enabled (repo) | {str(ci['actions_enabled_repo']).lower()} |")
    lines.append(f"| Latest CI run | {ci['latest_run']} |")
    lines.append(f"| Current main completed run | {ci['current_main_completed_run']} |")
    lines.append(f"| Last completed Swift CI success | {ci['last_success']} |")
    lines.append("")
    lines.append("## Regeneration")
    lines.append("")
    lines.append("```bash")
    lines.append("make lint")
    lines.append("make test-deep")
    lines.append(
        "python3 Tools/scripts/build-gate-receipt.py "
        "--lint-log runs/368-lint.log --test-log runs/368-test-deep.log "
        "--gate-log runs/368-gate.log --gate-done runs/368-gate.log.done "
        "--xcresult build/ApexAgent-UnitTests.xcresult "
        "--out runs/368-gate-receipt.json"
    )
    lines.append("python3 Tools/scripts/status-doc.py generate "
                 "--receipt runs/368-gate-receipt.json --out STATUS.md")
    lines.append("python3 Tools/scripts/status-doc.py check "
                 "--doc STATUS.md --receipt runs/368-gate-receipt.json")
    lines.append("```")
    lines.append("")

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(lines), encoding="utf-8")
    print(f"wrote {out} ({len(lines)} lines)")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    receipt = load_json(args.receipt)
    doc = Path(args.doc).read_text(encoding="utf-8")
    doc_json = extract_json_block(doc)
    facts = parse_fact_rows(doc)
    skips = parse_skip_rows(doc)
    coverage = parse_coverage_rows(doc)

    problems = compare_receipt(receipt, doc_json, facts, skips, coverage)
    problems.extend(guard_docs(args.guard_docs))
    if problems:
        print("STATUS DRIFT — FAIL", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1
    print(
        f"STATUS OK — HEAD {receipt['head'][:12]}, "
        f"{receipt['tests']['total']} tests, "
        f"{receipt['tests']['skipped']} skips, {len(receipt.get('coverage') or [])} coverage targets"
    )
    return 0


def cmd_guard(args: argparse.Namespace) -> int:
    problems = guard_docs(args.docs)
    if problems:
        print("STATUS GUARD — FAIL", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1
    print(f"STATUS GUARD OK — {len(args.docs)} docs point to STATUS.md with no stale status claims")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    generate = sub.add_parser("generate", help="write STATUS.md from a gate receipt")
    generate.add_argument("--receipt", required=True)
    generate.add_argument("--out", default="STATUS.md")
    generate.set_defaults(func=cmd_generate)

    check = sub.add_parser("check", help="verify STATUS.md against a receipt and guard docs")
    check.add_argument("--doc", default="STATUS.md")
    check.add_argument("--receipt", required=True)
    check.add_argument(
        "--guard-docs",
        nargs="+",
        default=["README.md", "TASK_MANIFEST.md", "NEXT_STEPS.md", "AGENTS.md"],
    )
    check.set_defaults(func=cmd_check)

    guard = sub.add_parser("guard", help="guard the status docs without a receipt")
    guard.add_argument(
        "--docs",
        nargs="+",
        default=["README.md", "TASK_MANIFEST.md", "NEXT_STEPS.md", "AGENTS.md"],
    )
    guard.set_defaults(func=cmd_guard)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())