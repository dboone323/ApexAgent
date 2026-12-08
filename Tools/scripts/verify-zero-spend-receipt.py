#!/usr/bin/env python3
"""Verify a zero-spend run's actual xcresult membership and exception scope."""

import argparse
import json
from pathlib import Path
import subprocess
import sys

PREFIX = "test://com.apple.xcode/ApexAgent/ApexAgentTests/"
PUBLIC = {
    PREFIX + "ApexAgentTests/testWebSearchToolDuckDuckGo()",
    PREFIX + "MCPRegistryTests/testPublicRegistryReturnsTwoLivePagesWithoutFallback()",
}
SEATBELT = PREFIX + "SeatbeltEscapeTests/"
PARTITIONS = ("ordinary", "seatbelt", "public")


def unique_ids(ids, label):
    if not isinstance(ids, list) or not ids or any(
        not isinstance(identifier, str) or not identifier.startswith("test://")
        for identifier in ids
    ):
        raise ValueError(f"{label}: missing or invalid XCTest case IDs")
    if len(set(ids)) != len(ids):
        raise ValueError(f"{label}: duplicate XCTest case IDs")
    return set(ids)


def case_identity(node):
    url = node.get("nodeIdentifierURL")
    identifier = node.get("nodeIdentifier")
    prefix = "test://com.apple.xcode/ApexAgent/"
    if not isinstance(url, str) or not url.startswith(prefix):
        raise ValueError("test case has no valid Xcode identifier URL")
    target, sep, _ = url[len(prefix):].partition("/")
    if not sep or not target or not isinstance(identifier, str) or "/" not in identifier:
        raise ValueError("test case has no valid Xcode method identifier")
    if any(not part or part in (".", "..") for part in identifier.split("/")):
        raise ValueError("invalid Xcode method identifier components")
    # Enumeration uses nodeIdentifier, the exact case name emitted by Xcode.
    # The separately reported URL sometimes drops the final empty parentheses.
    # Retain the full method identity, and require the two fields to agree.
    exact = f"{prefix}{target}/{identifier}"
    if url != exact and not (identifier.endswith("()") and url == exact[:-2]):
        raise ValueError("Xcode case method and identifier URL disagree")
    return exact


def test_ids(node):
    if isinstance(node, dict):
        if node.get("nodeType") == "Test Case":
            yield case_identity(node)
        for value in node.values():
            yield from test_ids(value)
    elif isinstance(node, list):
        for value in node:
            yield from test_ids(value)


def extract(bundle, label):
    data = subprocess.check_output(
        ["/usr/bin/xcrun", "xcresulttool", "get", "test-results", "tests",
         "--path", str(bundle)],
        text=True,
    )
    return unique_ids(list(test_ids(json.loads(data))), label)


def check_equal(actual, expected, label):
    if actual != expected:
        raise ValueError(
            f"{label}: missing={sorted(expected - actual)}; "
            f"unexpected={sorted(actual - expected)}"
        )


def verify(args):
    canonical = unique_ids(json.loads(args.expected_roster.read_text()), "canonical plan")
    observed = {label: extract(getattr(args, label), label) for label in PARTITIONS}
    check_equal(observed["public"], PUBLIC, "public exception group")
    check_equal(
        observed["seatbelt"],
        {identifier for identifier in canonical if identifier.startswith(SEATBELT)},
        "native Seatbelt exception group",
    )
    union = set().union(*observed.values())
    if len(union) != sum(map(len, observed.values())):
        raise ValueError("duplicate test across execution partitions")
    check_equal(union, canonical, "canonical roster")
    check_equal(extract(args.merged, "merged"), canonical, "merged receipt")
    return {name: len(cases) for name, cases in observed.items()} | {
        "canonical": len(canonical)
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected-roster", type=Path, required=True,
                        help="case IDs independently enumerated from the canonical plan")
    for name in (*PARTITIONS, "merged"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    try:
        print(json.dumps(verify(parser.parse_args()), sort_keys=True))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Unverified zero-spend receipt: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
