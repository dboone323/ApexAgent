#!/usr/bin/env python3
"""Fail-first test: the zero-spend gate must allow a local Ollama server.

Daniel's ruling (2026-12-25): Ollama is a local model only, i.e. zero spend.
The gate must not refuse while a local ollama process is running, while still
refusing an active xcodebuild/xctest build.

The test extracts the gate's real idle() function and swaps its pgrep for a
stub that reports a chosen set of commands as active, so the refusal logic is
exercised deterministically without needing real builds.
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys
import tempfile


def extract_idle(script: pathlib.Path) -> str:
    text = script.read_text()
    match = re.search(r"^idle\(\) \{.*?^\}", text, re.S | re.M)
    if not match:
        raise SystemExit("idle() not found in gate script")
    return match.group(0)


def run_idle(gate: pathlib.Path, active: set[str]) -> tuple[int, str]:
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        pgrep = root / "pgrep"
        pgrep.write_text(
            "#!/bin/sh\n"
            'cmd=""\n'
            'for a in "$@"; do cmd="$a"; done\n'
            'if printf "%s\\n" "$ACTIVE" | grep -qx "$cmd"; then exit 0; fi\n'
            "exit 1\n"
        )
        pgrep.chmod(0o755)

        idle_sh = root / "idle.sh"
        idle_sh.write_text(
            extract_idle(gate).replace("/usr/bin/pgrep", "pgrep") + "\nidle\n"
        )
        env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "ACTIVE": "\n".join(sorted(active))}
        result = subprocess.run(["/bin/bash", str(idle_sh)], capture_output=True, text=True, env=env)
        return result.returncode, (result.stderr or result.stdout).strip()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "gate",
        nargs="?",
        default=str(pathlib.Path(__file__).with_name("run-zero-spend-macos-gate.sh")),
    )
    gate = pathlib.Path(parser.parse_args().gate)

    rc, err = run_idle(gate, {"ollama"})
    if rc != 0:
        print(f"FAIL: gate refused with local ollama active (rc={rc}): {err}")
        return 1

    rc2, err2 = run_idle(gate, {"xcodebuild"})
    if rc2 != 75:
        print(f"FAIL: gate did not refuse an active xcodebuild (rc={rc2}): {err2}")
        return 1

    print("PASS: local ollama allowed; active xcodebuild still refused")
    return 0


if __name__ == "__main__":
    sys.exit(main())
