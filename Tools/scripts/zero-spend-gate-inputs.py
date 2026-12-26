"""Preflight and runtime inputs for the standalone zero-spend Mac gate."""

import json
import os
from pathlib import Path
import plistlib
import re
import selectors
import shutil
import signal
import subprocess
import sys
import time

MCP = "@modelcontextprotocol/server-filesystem"
APP_ENV = "APEX_MODEL_PROVIDER"
KEYCHAIN_SUBPATH = "Library/Keychains"
KEYCHAIN_ALLOW_ENV = "APEX_ZERO_SPEND_KEYCHAIN_ALLOW"
TARGETS = {"ApexAgentTests", "ApexAgentIntelligenceTests", "ApexAgentContainerTests"}
HOST_CREDENTIAL_SUBPATHS = (
    ".aws",
    ".azure",
    ".cargo/credentials",
    ".cargo/credentials.toml",
    ".claude",
    ".codex",
    ".config/gh",
    ".config/github-copilot",
    ".config/gcloud",
    ".config/op",
    ".docker",
    ".gem/credentials",
    ".git-credentials",
    ".gnupg",
    ".kube",
    ".netrc",
    ".npmrc",
    ".pypirc",
    ".ssh",
    "Library/Application Support/ApexAgent",
)


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def cache_check(warm, npm_cache, roster, tree):
    provenance = json.loads(roster.read_text())
    if provenance["tree"] != tree:
        raise ValueError("independent canonical roster is not for the admitted source tree")
    ids = provenance["case_ids"]
    if not ids or not all(isinstance(i, str) and i.startswith("test://") for i in ids):
        raise ValueError("canonical roster has no valid cases")
    if len(set(ids)) != len(ids):
        raise ValueError("canonical roster contains duplicate cases")
    pinned = Path("ApexAgent.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
    pins = json.loads(pinned.read_text())["pins"]
    if not pins:
        raise ValueError("no SwiftPM source pins")
    checkout_dir = warm / "SourcePackages/checkouts"
    checkouts = {p.name.lower(): p for p in checkout_dir.iterdir()}
    for pin in pins:
        identity = pin["identity"].lower()
        checkout = checkouts[identity]
        revision = run("/usr/bin/git", "-C", str(checkout), "rev-parse", "HEAD")
        if revision != pin["state"]["revision"] or run(
            "/usr/bin/git", "-c", "core.fsmonitor=false", "-C", str(checkout),
            "status", "--porcelain", "--untracked-files=normal",
        ):
            raise ValueError(f"SwiftPM cached checkout does not match its clean pin: {identity}")
    if not (npm_cache / "_cacache").is_dir():
        raise ValueError("npm offline content cache is missing")
    manifests = list(npm_cache.glob(f"_npx/*/node_modules/{MCP}/package.json"))
    if not manifests or not any(
        json.loads(p.read_text()).get("name") == MCP and json.loads(p.read_text()).get("version")
        for p in manifests
    ):
        raise ValueError("real cached MCP filesystem server missing")
    print(f"Admitted {len(pins)} clean SwiftPM pins and {len(ids)} canonical test IDs.")


def build_profile(owner_home, listeners=(), gh_paths=(), keychain_allow=()):
    """Build the ordinary loopback + host-credential Seatbelt profile text."""
    resolved_home = Path(owner_home).resolve()
    lines = ["(version 1)", "(allow default)", "(deny network*)"]
    lines += [
        '(allow network-bind (local ip "localhost:*"))',
        '(allow network-inbound (local ip "localhost:*"))',
        '(allow network-outbound (remote ip "localhost:*"))',
    ]
    # The real synthetic OAuth fixture must access its per-space Keychain item.
    # Keep the network restriction; deny the OS Keychain by default and permit
    # only explicit per-space paths supplied by the gate runner.
    for relative in HOST_CREDENTIAL_SUBPATHS:
        subpath = json.dumps(str(resolved_home / relative))
        lines.append(f"(deny file-read* file-write* (subpath {subpath}))")
    keychain = json.dumps(str(resolved_home / KEYCHAIN_SUBPATH))
    lines.append(f"(deny file-read* file-write* (subpath {keychain}))")
    for raw in sorted(set(keychain_allow)):
        allow_path = Path(raw).resolve()
        lines.append(f"(allow file-read* file-write* (literal {json.dumps(str(allow_path))}))")
    for p in sorted(set(gh_paths)):
        lines.append(f"(deny process-exec (literal {json.dumps(str(p))}))")
    # Local Ollama (11434) is a local model only — zero spend per Daniel's
    # 2026-12-25 ruling — so its listener is allowlisted; every other listener
    # and the gateway port remain denied.
    for port in sorted((set(listeners) | {18789}) - {11434}):
        lines.append(f"(deny network-outbound (remote ip \"localhost:{port}\"))")
    return "\n".join(lines) + "\n"


def profile(path, owner_home):
    lsof = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fn"],
        capture_output=True, text=True, check=False,
    )
    if lsof.returncode not in (0, 1) or lsof.stderr.strip():
        raise ValueError("could not verify current local listeners")
    listeners = {int(p) for p in re.findall(r"^n.*:(\d+)$", lsof.stdout, re.M)}
    if 11434 in listeners:
        # Local Ollama is zero spend (Daniel's 2026-12-25 ruling): allow its
        # listener rather than refusing the gate.
        print("Local Ollama listener allowed (zero spend)")
    gh = shutil.which("gh")
    gh_paths = {Path(gh), Path(gh).resolve(strict=True)} if gh else set()
    keychain_allow = tuple(
        p for p in os.environ.get(KEYCHAIN_ALLOW_ENV, "").split(os.pathsep) if p
    )
    path.write_text(
        build_profile(owner_home, listeners=listeners, gh_paths=gh_paths, keychain_allow=keychain_allow)
    )
    subprocess.run(["/usr/bin/sandbox-exec", "-f", str(path), "/usr/bin/true"], check=True)
    print(f"Loaded ordinary loopback profile; denied {len(listeners)} existing TCP listeners.")


# Inspect generated launch metadata only. Never resolve the values or look up
# credentials from the host. This check complements the scrubbed parent env.
PAID_PROVIDER_KEYS = {
    "ANTHROPIC_API_KEY", "EXA_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY",
    "GROQ_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY", "XAI_API_KEY", "ZAI_API_KEY",
    "BRAVE_SEARCH_API_KEY", "TAVILY_API_KEY",
}


def validate_plan_environment(node):
    if isinstance(node, list):
        for entry in node:
            validate_plan_environment(entry)
    elif isinstance(node, dict):
        for key, value in node.items():
            if key in {"EnvironmentVariables", "TestingEnvironmentVariables"}:
                if not isinstance(value, dict):
                    raise ValueError("invalid test-plan environment")
                if any(value.get(name, "") != "" for name in PAID_PROVIDER_KEYS):
                    raise ValueError("disallowed provider environment entry in test plan")
                if value.get(APP_ENV, "appleOnDevice") != "appleOnDevice":
                    raise ValueError("disallowed provider environment entry in test plan")
            else:
                validate_plan_environment(value)


def private_plan(source, dest, home):
    data = plistlib.loads(source.read_bytes())
    validate_plan_environment(data)
    configs = [c for c in data["TestConfigurations"] if c.get("IsEnabled", True)]
    if len(configs) != 1:
        raise ValueError("unexpected canonical test configuration count")
    targets = configs[0]["TestTargets"]
    if {t["BlueprintName"] for t in targets} != TARGETS or not data.get("CodeCoverageBuildableInfos"):
        raise ValueError("canonical targets or coverage changed")
    if any(t.get("OnlyTestIdentifiers") or t.get("SkipTestIdentifiers") for t in targets):
        raise ValueError("canonical test plan unexpectedly filters case IDs")
    t = next(t for t in targets if t["BlueprintName"] == "ApexAgentTests")
    env = t["EnvironmentVariables"]
    if env.get("APEX_TEST_MODE") != "1":
        raise ValueError("public target not in isolated test mode")
    t.setdefault("CommandLineArguments", []).extend(
        ["-apex.braveSearchAPIKey", "", "-apex.tavilyAPIKey", ""]
    )
    env.update({
        "HOME": str(home), "CFFIXED_USER_HOME": str(home), "GH_CONFIG_DIR": str(home / "gh"),
        "BRAVE_SEARCH_API_KEY": "", "TAVILY_API_KEY": "", APP_ENV: "appleOnDevice",
        "npm_config_offline": "true",
    })
    with dest.open("xb") as stream:
        plistlib.dump(data, stream)


def group_exists(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False


def stop_group(process):
    # Waiting for the launcher PID alone is insufficient: children may still
    # occupy the group after the launcher responded to the first signal.
    for sig, grace in ((signal.SIGINT, 2), (signal.SIGTERM, 2), (signal.SIGKILL, None)):
        process.poll()  # Reap the launcher if it has already exited.
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            break
        until = None if grace is None else time.monotonic() + grace
        next_notice = time.monotonic() + 8
        while True:
            process.poll()
            if not group_exists(process.pid):
                return
            now = time.monotonic()
            if until is not None and now >= until:
                break
            if until is None and now >= next_notice:
                print("Scoped group has not exited after SIGKILL; retaining gate lock.",
                      file=sys.stderr, flush=True)
                next_notice = now + 8
            time.sleep(0.05)
    process.wait()


def run_test(wall_seconds, argv):
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt

    previous_int = signal.getsignal(signal.SIGINT)
    previous = signal.signal(signal.SIGTERM, interrupted)
    try:
        with subprocess.Popen(argv, start_new_session=True, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as process:
            start = time.monotonic()
            deadline = start + wall_seconds
            began = False
            tail = b""
            try:
                with selectors.DefaultSelector() as stream:
                    stream.register(process.stdout, selectors.EVENT_READ)
                    while True:
                        limit = deadline if began else min(deadline, start + 105)
                        seconds = limit - time.monotonic()
                        if seconds <= 0 or not stream.select(seconds) or time.monotonic() >= limit:
                            raise subprocess.TimeoutExpired(argv, wall_seconds)
                        data = os.read(process.stdout.fileno(), 65536)
                        if not data:
                            seconds = limit - time.monotonic()
                            if seconds <= 0:
                                raise subprocess.TimeoutExpired(argv, wall_seconds)
                            rc = process.wait(timeout=seconds)
                            if rc == 0 and not began:
                                raise ValueError("Xcode exited successfully without starting a test")
                            if group_exists(process.pid):
                                print("Launcher exited with remaining scoped processes.",
                                      file=sys.stderr, flush=True)
                                return 125
                            return rc if rc >= 0 else 128 - rc
                        sys.stdout.buffer.write(data)
                        sys.stdout.buffer.flush()
                        if not began:
                            search = tail + data
                            began = bool(re.search(rb"Test Suite [^\n]+ started|Test run started", search))
                            tail = search[-2048:]
            except subprocess.TimeoutExpired:
                print("XCTest deadline reached: " + (
                    "tests started but did not finish" if began else "no test started"
                ), file=sys.stderr, flush=True)
                return 124
            except KeyboardInterrupt:
                return 130
            finally:
                process.poll()
                if group_exists(process.pid):
                    # Further ordinary interrupts must not let the gate parent
                    # publish completion while a member can still be running.
                    signal.signal(signal.SIGINT, signal.SIG_IGN)
                    signal.signal(signal.SIGTERM, signal.SIG_IGN)
                    print("Stopping the scoped Xcode process group.", file=sys.stderr, flush=True)
                    stop_group(process)
    finally:
        signal.signal(signal.SIGINT, previous_int)
        signal.signal(signal.SIGTERM, previous)


def main():
    mode, *args = sys.argv[1:]
    if mode == "cache":
        cache_check(*map(Path, args[:3]), args[3])
    elif mode == "profile":
        profile(*map(Path, args))
    elif mode == "validate-plan":
        validate_plan_environment(plistlib.loads(Path(args[0]).read_bytes()))
    elif mode == "public-plan":
        private_plan(*map(Path, args))
    elif mode == "run":
        wall_seconds, *argv = args
        sys.exit(run_test(int(wall_seconds), argv))
    elif mode == "exclusion-skips":
        roster_data = json.loads(Path(args[0]).read_text())
        roster = set(roster_data["case_ids"] if isinstance(roster_data, dict) else roster_data)
        data = json.loads(Path(args[1]).read_text())
        entries = data.get("exclusions", []) if isinstance(data, dict) else data
        identifiers = set()
        for entry in entries:
            identifier = entry["id"] if isinstance(entry, dict) else entry
            if not isinstance(identifier, str) or not identifier.startswith("test://"):
                raise ValueError("policy exclusion: missing or invalid test:// ID")
            identifiers.add(identifier)
        if len(identifiers) != len(entries):
            raise ValueError("policy exclusions contain duplicate IDs")
        unknown = sorted(identifiers - roster)
        if unknown:
            raise ValueError(f"policy exclusions not in canonical roster: {unknown}")
        for identifier in sorted(identifiers):
            print("-skip-testing:" + identifier[len("test://com.apple.xcode/ApexAgent/"):])
    elif mode == "roster":
        cases = json.loads(Path(args[0]).read_text())["case_ids"]
        Path(args[1]).write_text(json.dumps(cases) + "\n")
    elif mode == "summary":
        name, summary, build = args
        tests = json.loads(Path(summary).read_text())
        diagnostics = json.loads(Path(build).read_text())
        if (
            tests["result"] != "Passed" or tests["failedTests"] or tests["expectedFailures"]
            or tests["passedTests"] == 0
            or tests["totalTestCount"] != tests["passedTests"] + tests["skippedTests"]
            or diagnostics.get("warningCount") != 0 or diagnostics.get("errorCount") != 0
            or (name == "ui" and (tests["totalTestCount"] != 1 or tests["skippedTests"]))
        ):
            raise ValueError(f"{name} test or source-diagnostic threshold not met")
        print(name + " result: " + json.dumps({
            k: tests[k] for k in ("totalTestCount", "passedTests", "failedTests",
                                  "expectedFailures", "skippedTests")
        }))
    else:
        raise ValueError("unknown gate input operation")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Zero-spend gate refused: {error}")
