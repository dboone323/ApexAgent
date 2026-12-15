"""Check whole-suite coverage against an independent unfiltered plan enumeration.

make coverage reads the unit receipt produced by test-deep or the protected
Mac runner. This is unit evidence only, never a verdict on native UI.
For LLVM set COVERAGE_RESULT and COVERAGE_ROSTER (tree and case_ids).
For an explicit llvm-cov export, supply <export>.receipt.json from the suite
runner with tree, suite, sha256 of export bytes, case_ids observed and summary
(Xcode count keys). A bare SwiftPM cache cannot establish suite membership.
"""
import hashlib
import json
import math
import os
from pathlib import Path
import runpy
import subprocess
import sys
from decimal import Decimal
from fractions import Fraction
from coverage_receipt import RECEIPT, SUITE, current_tree, digest

identity = runpy.run_path(str(Path(__file__).with_name("verify-zero-spend-receipt.py")))



def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def counts(covered, total, value, scale, allow_empty=False):
    require(type(total) is int and type(covered) is int and
            0 <= covered <= total and (total or allow_empty), "invalid line counts")
    require(type(value) in (int, float) and 0 <= value <= scale and
            math.isclose(value, covered * scale / (total or 1), rel_tol=1e-12),
            "invalid or inconsistent coverage")
    return covered, total


def metrics(data, targets):
    if targets is None:
        require(len(data["data"]) == 1 and "lineCoverage" not in data,
                "expected one llvm-cov aggregate")
        lines = data["data"][0]["totals"]["lines"]
        return counts(lines["covered"], lines["count"], lines["percent"], 100)

    rows = data["targets"]
    require("data" not in data and len(rows) == len(targets) and
            {row["name"] for row in rows} == targets, "incomplete coverage targets")

    def lines(row, empty=False):
        return counts(row["coveredLines"], row["executableLines"], row["lineCoverage"], 1, empty)

    overall = lines(data)
    require(tuple(map(sum, zip(*(lines(row, True) for row in rows)))) == overall,
            "target totals disagree")
    return overall


def verify(summary, observed, expected):
    require(observed == expected, f"case mismatch: {len(expected-observed)} missing, "
            f"{len(observed-expected)} unexpected")
    for key in ("passedTests", "skippedTests", "failedTests", "expectedFailures", "totalTestCount"):
        require(type(summary[key]) is int and summary[key] >= 0, "invalid test counts")
    require(summary["result"] == "Passed" and not summary["failedTests"] and
            not summary["expectedFailures"] and summary["passedTests"] > 0 and
            summary["passedTests"] + summary["skippedTests"] == summary["totalTestCount"]
            == len(expected), "unsuccessful or incomplete suite")


def evaluate(path, roster, tree, minimum):
    require(minimum.is_finite() and 0 <= minimum <= 100, "invalid minimum")
    require(path.exists(), f"missing coverage result {path}")
    require(roster["tree"] == tree, "canonical roster tree mismatch")
    expected = identity["unique_ids"](roster["case_ids"], "canonical")
    plan = json.loads(Path(SUITE + ".xctestplan").read_text())
    prefix = "test://com.apple.xcode/ApexAgent/"
    suites = {prefix + t["target"]["name"] for t in plan["testTargets"]}
    require({case.rsplit("/", 2)[0] for case in expected} == suites,
            "incomplete plan roster")
    if path.is_dir():
        summary = json.loads(subprocess.check_output([
            "xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(path)]))
        require(summary["environmentDescription"].split(" · ")[0] == SUITE, "wrong plan")
        verify(summary, identity["extract"](path, "bundle"), expected)
        raw = subprocess.check_output(["xcrun", "xccov", "view", "--report", "--json", str(path)])
        targets = {t["name"] + ".framework" for t in plan["defaultOptions"]["codeCoverage"]["targets"]}
    else:
        receipt = json.loads(Path(str(path) + ".receipt.json").read_text())
        raw = path.read_bytes()
        require(receipt["tree"] == tree and receipt["suite"] == SUITE and
                receipt["sha256"] == hashlib.sha256(raw).hexdigest(), "wrong llvm-cov receipt")
        verify(receipt["summary"], identity["unique_ids"](receipt["case_ids"], "export"), expected)
        targets = None
    covered, total = metrics(json.loads(raw), targets)
    percent = Fraction(100 * covered, total)
    print(f"{SUITE} tree={tree} cases={len(expected)} covered={covered}/{total} "
          f"({float(percent):.8g}%, minimum {minimum}%)", flush=True)
    require(percent >= minimum, "below minimum overall coverage")


if __name__ == "__main__":
    try:
        require(len(sys.argv) <= 2, "expected at most one result path")
        tree = current_tree()
        value = sys.argv[1] if len(sys.argv) == 2 else os.getenv("COVERAGE_RESULT")
        if value and Path(value).is_file():
            path = Path(value)
            roster = json.loads(Path(os.environ["COVERAGE_ROSTER"]).read_text())
        else:
            roster = json.loads(RECEIPT.read_text())
            require(roster["state"] == "complete" and roster["tree"] == tree,
                    "incomplete or stale unit run")
            path = Path(value or roster["bundle"])
            require(str(path.absolute()) == roster["bundle"] and path.is_dir()
                    and not path.is_symlink() and digest(path) == roster["sha256"],
                    "unit bundle differs from recorded run")
        evaluate(path, roster, tree, Decimal(os.getenv("MIN_OVERALL_COVERAGE", "55.0")))
    except (OSError, ValueError, ArithmeticError, LookupError, TypeError, AttributeError,
            subprocess.CalledProcessError) as error:
        sys.exit(f"Coverage rejected: {error}")
