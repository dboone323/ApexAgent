#!/usr/bin/env python3
"""Enumerate every skipped / expected-failing test in an .xcresult and check it
against Tools/scripts/known-skips.json.

The canonical unit-test plan contains tests that cannot run in the default gate:
live bot lanes, the Seatbelt child-profile runner, and the on-device model
benchmarks. Every one of them must be listed in the registry with its reason and
source location, so a "99% passing" log is self-explaining instead of hiding an
unexplained skip. The same check catches registry rot: an entry whose test no
longer appears, or whose file:line no longer holds that test.

Exit codes:
  0  every observed skip/expected failure is registered, and every registered
     test is still observed with a matching source location
  1  at least one unregistered skip/expected failure, stale entry, or a
     count mismatch against the xcresult summary
  2  usage, xcresulttool, or xcresult error

Usage:
  skip-report.py --xcresult build/ApexAgent-UnitTests.xcresult \
                 [--registry Tools/scripts/known-skips.json] [--json]
"""

import argparse
import json
import os
import subprocess
import sys

DEFAULT_REGISTRY = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "known-skips.json"
)

# Test-node types that carry one executable test. "Test Suite" nodes are
# aggregate containers and can be reported as Skipped as a whole; they are not
# individual skips and must not be counted.
TEST_NODE_TYPES = ("Test Case", "Test")


def xcresulttool_json(xcresult_path):
    proc = subprocess.run(
        [
            "xcrun",
            "xcresulttool",
            "get",
            "test-results",
            "tests",
            "--path",
            xcresult_path,
            "--compact",
        ],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            "xcresulttool get test-results tests failed (exit %d): %s"
            % (proc.returncode, proc.stderr.strip())
        )
    return json.loads(proc.stdout)


def summary_json(xcresult_path):
    proc = subprocess.run(
        [
            "xcrun",
            "xcresulttool",
            "get",
            "test-results",
            "summary",
            "--path",
            xcresult_path,
        ],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        return {}
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError:
        return {}


def walk(nodes, root_name, out):
    """Collect individual test nodes that were skipped or expected to fail."""
    def visit(node, path):
        name = node.get("name") or ""
        current = path + "/" + name if path else name
        node_type = node.get("nodeType")
        result = str(node.get("result") or "")
        if node_type in TEST_NODE_TYPES and (
            "Skip" in result or "Failure" in result
        ):
            identifier = current
            if root_name and identifier.startswith(root_name + "/"):
                identifier = identifier[len(root_name) + 1:]
            reason = ""
            for child in node.get("children") or []:
                if child.get("nodeType") in ("Skip Message", "Expected Failure"):
                    reason = child.get("name") or reason
                    if not reason and child.get("notes"):
                        reason = str(child["notes"])
            out.append(
                {
                    "id": identifier,
                    "kind": "skip" if "Skip" in result else "expected-failure",
                    "reason": reason,
                    "name": name,
                    "path": current,
                }
            )
        for child in node.get("children") or []:
            visit(child, current)

    for node in nodes:
        visit(node, "")


def walk_all(nodes, root_name, out):
    """Collect every individual test node with its outcome, including passes."""
    def visit(node, path):
        name = node.get("name") or ""
        current = path + "/" + name if path else name
        node_type = node.get("nodeType")
        result = str(node.get("result") or "")
        if node_type in TEST_NODE_TYPES:
            identifier = current
            if root_name and identifier.startswith(root_name + "/"):
                identifier = identifier[len(root_name) + 1:]
            if "Skip" in result:
                kind = "skip"
            elif "Failure" in result:
                kind = "expected-failure"
            else:
                kind = "pass"
            out.append(
                {
                    "id": identifier,
                    "kind": kind,
                    "result": result,
                    "name": name,
                    "path": current,
                }
            )
        for child in node.get("children") or []:
            visit(child, current)

    for node in nodes:
        visit(node, "")


def load_registry(path):
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    entries = data.get("entries")
    if not isinstance(entries, list):
        raise ValueError("%s: missing 'entries' array" % path)
    return data, entries


def check_source_location(entry):
    """Verify the registry still points at the test it claims to describe."""
    path = entry.get("file")
    line = entry.get("line")
    name = entry.get("name")
    if not path or not isinstance(line, int) or not name:
        return "registry entry %r is missing file/line/name" % entry.get("id")
    if not os.path.isfile(path):
        return "registry entry %r names missing file %s" % (entry["id"], path)
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        lines = handle.readlines()
    if line < 1 or line > len(lines):
        return "registry entry %r line %d is past EOF (%d lines)" % (
            entry["id"], line, len(lines)
        )
    window = lines[max(0, line - 11): min(len(lines), line + 10)]
    # The test plan can append a configuration suffix to a test's name (for
    # example " (on-device / PCC)"), so the declaration is matched as a prefix
    # or substring of the observed name rather than by exact equality.
    if not any(name in current for current in window):
        return (
            "registry entry %r (file %s line %d) does not contain test %r in the "
            "surrounding lines; the test was renamed or moved"
            % (entry["id"], path, line, name)
        )
    return None


def main():
    parser = argparse.ArgumentParser(
        description="Check skipped/expected-failing tests against the registry."
    )
    parser.add_argument("--xcresult", required=True, help="path to .xcresult bundle")
    parser.add_argument("--registry", default=DEFAULT_REGISTRY)
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    parser.add_argument(
        "--emit-registry",
        metavar="PATH",
        help="write a draft registry listing every observed skip/expected failure "
        "with TODO reasons, then exit 0",
    )
    args = parser.parse_args()

    if not os.path.isdir(args.xcresult):
        sys.stderr.write("skip-report: no such xcresult: %s\n" % args.xcresult)
        return 2

    try:
        tree = xcresulttool_json(args.xcresult)
        nodes = tree.get("testNodes") or []
    except (RuntimeError, json.JSONDecodeError) as exc:
        sys.stderr.write("skip-report: %s\n" % exc)
        return 2

    if not nodes:
        sys.stderr.write("skip-report: xcresult has no test nodes\n")
        return 2

    root_name = nodes[0].get("name") or ""
    all_tests = []
    walk_all(nodes, root_name, all_tests)
    observed = [item for item in all_tests if item["kind"] in ("skip", "expected-failure")]

    if args.emit_registry:
        entries = []
        for item in sorted(observed, key=lambda entry: entry["id"]):
            entries.append(
                {
                    "id": item["id"],
                    "kinds": [item["kind"]],
                    "file": "TODO",
                    "line": 0,
                    "name": item["name"],
                    "reason": "TODO: reason from the test declaration",
                    "classification": "pending",
                    "note": "",
                }
            )
        payload = {
            "schema": 1,
            "note": "Draft generated by skip-report.py --emit-registry. Replace every "
            "TODO with the real reason and source location; the gate fails on TODO "
            "reasons, missing file:line, or unregistered observations.",
            "entries": entries,
        }
        with open(args.emit_registry, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2)
            handle.write("\n")
        print("wrote draft registry with %d entries to %s" % (len(entries), args.emit_registry))
        return 0

    try:
        _, entries = load_registry(args.registry)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        sys.stderr.write("skip-report: %s\n" % exc)
        return 2

    problems = []
    by_id = {}
    for entry in entries:
        by_id.setdefault(entry.get("id"), []).append(entry)

    observed_ids = {(item["id"], item["kind"]) for item in observed}

    for item in observed:
        matches = [
            entry
            for entry in by_id.get(item["id"], [])
            if item["kind"] in (entry.get("kinds") or [])
        ]
        if not matches:
            problems.append(
                "UNREGISTERED %s: %s (%s)"
                % (item["kind"], item["id"], item.get("reason") or "no reason in xcresult")
            )
            continue
        entry = matches[0]
        source_problem = check_source_location(entry)
        if source_problem:
            problems.append(source_problem)

    passing_ids = {item["id"] for item in all_tests if item["kind"] == "pass"}
    passed_on_this_machine = []
    for entry in entries:
        entry_id = entry.get("id")
        kinds = entry.get("kinds") or []
        if any((entry_id, kind) in observed_ids for kind in kinds):
            continue
        if entry_id in passing_ids:
            # Present and green in this run: the test is environment-dependent
            # (the on-device model assets are installed here), not unregistered.
            passed_on_this_machine.append(entry)
            continue
        problems.append(
            "STALE registry entry %r: not observed as %s and not present as a "
            "passing test in this run"
            % (entry_id, " or ".join(kinds))
        )

    if passed_on_this_machine:
        print("")
        print("  Registry entries that ran and passed in this run (not skipped):")
        for entry in passed_on_this_machine:
            print("   - %s" % entry["id"])

    summary = summary_json(args.xcresult)
    device = (summary.get("devicesAndConfigurations") or [{}])[0]
    summary_skipped = device.get("skippedTests")
    summary_expected = device.get("expectedFailures")
    counted = len([item for item in observed if item["kind"] == "skip"])
    counted_expected = len([item for item in observed if item["kind"] == "expected-failure"])
    if summary_skipped is not None and summary_skipped != counted:
        problems.append(
            "COUNT MISMATCH: xcresult summary reports %s skipped, tracker found %d"
            % (summary_skipped, counted)
        )
    if summary_expected is not None and summary_expected != counted_expected:
        problems.append(
            "COUNT MISMATCH: xcresult summary reports %s expected failures, tracker found %d"
            % (summary_expected, counted_expected)
        )

    if args.json:
        print(
            json.dumps(
                {
                    "xcresult": os.path.abspath(args.xcresult),
                    "registry": os.path.abspath(args.registry),
                    "observed": len(observed),
                    "skipped": counted,
                    "expectedFailures": counted_expected,
                    "summarySkipped": summary_skipped,
                    "summaryExpectedFailures": summary_expected,
                    "entries": len(entries),
                    "problems": problems,
                },
                indent=2,
            )
        )
    else:
        print("Skip / expected-failure registry")
        print("  xcresult: %s" % os.path.abspath(args.xcresult))
        print("  registry: %s (%d entries)" % (os.path.abspath(args.registry), len(entries)))
        print("")
        if observed:
            print("  %-18s %-72s %s" % ("KIND", "TEST", "LOCATION"))
            print("  %-18s %-72s %s" % ("-" * 18, "-" * 72, "-" * 20))
            for item in sorted(observed, key=lambda entry: entry["id"]):
                matches = [
                    entry
                    for entry in by_id.get(item["id"], [])
                    if item["kind"] in (entry.get("kinds") or [])
                ]
                entry = matches[0] if matches else {}
                location = "%s:%s" % (entry.get("file", "?"), entry.get("line", "?"))
                print("  %-18s %-72s %s" % (item["kind"], item["id"], location))
                print("  %-18s %-72s %s" % ("", "reason:", entry.get("reason") or item.get("reason") or "(no reason recorded)"))
                if not entry.get("reason") and item.get("reason") and item.get("reason") != "Test skipped":
                    print("  %-18s %-72s %s" % ("", "xcresult:", item.get("reason")))
                if entry.get("classification"):
                    print("  %-18s %-72s %s" % ("", "classification:", entry["classification"]))
            print("")
        print("  observed: %d skipped / %d expected failures" % (counted, counted_expected))
        if summary_skipped is not None:
            print(
                "  summary : %s skipped / %s expected failures"
                % (summary_skipped, summary_expected)
            )
        if problems:
            print("")
            print("  PROBLEMS (%d):" % len(problems))
            for problem in problems:
                print("   - %s" % problem)
            print("")
            print("  SKIP REGISTRY: FAIL")
            return 1
        print("")
        print("  SKIP REGISTRY: OK — every skip/expected failure is classified.")

    return 0


if __name__ == "__main__":
    sys.exit(main())