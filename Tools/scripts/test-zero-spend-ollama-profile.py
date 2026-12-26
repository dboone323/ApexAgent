#!/usr/bin/env python3
"""Fail-first test: the zero-spend profile must allow a local Ollama listener.

Daniel's ruling (2026-12-25): Ollama is local model only, i.e. zero spend.
The generated Seatbelt profile must not deny port 11434 and profile() must not
raise while the local Ollama listener is active; all other listeners (e.g. the
gateway port 18789) stay denied.
"""
import argparse
import pathlib
import runpy
import sys
import tempfile


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "inputs",
        nargs="?",
        default=str(pathlib.Path(__file__).with_name("zero-spend-gate-inputs.py")),
    )
    inputs = pathlib.Path(parser.parse_args().inputs)
    mod = runpy.run_path(str(inputs))

    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        home = root / "home"
        home.mkdir()

        text = mod["build_profile"](home, listeners={11434, 18789}, gh_paths=set(), keychain_allow=())
        if "localhost:11434" in text:
            print("FAIL: profile still denies local Ollama (11434)")
            return 1
        if "localhost:18789" not in text:
            print("FAIL: profile no longer denies the gateway port 18789")
            return 1

        try:
            mod["profile"](root / "runtime.sb", home)
        except Exception as exc:  # noqa: BLE001 - surface the exact refusal
            print(f"FAIL: profile() raised with local Ollama listener: {exc}")
            return 1

    print("PASS: local Ollama allowed; other listeners still denied")
    return 0


if __name__ == "__main__":
    sys.exit(main())
