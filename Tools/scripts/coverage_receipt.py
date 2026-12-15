"""Record only a new unit bundle from a successful, independently enumerated run."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

SUITE = "ApexAgent-UnitTests"
RECEIPT = Path("runs/coverage.json")


def current_tree():
    # The protected runner admits an exact staged tree, not necessarily HEAD.
    def git(*args):
        return subprocess.check_output(["git", "-c", "core.fsmonitor=false", *args], text=True).strip()

    if git("diff", "--name-only") or git("ls-files", "--others", "--exclude-standard"):
        raise ValueError("coverage requires a clean worktree or exact staged tree")
    return git("write-tree")


def digest(bundle):
    result = hashlib.sha256()
    for path in sorted(bundle.rglob("*")):
        if path.is_symlink():
            raise ValueError("unexpected symlink in result bundle")
        if path.is_file():
            content = hashlib.sha256()
            with path.open("rb") as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    content.update(chunk)
            result.update(str(path.relative_to(bundle)).encode() + b"\0" + content.digest())
    return result.hexdigest()


def publish(record):
    RECEIPT.parent.mkdir(exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=RECEIPT.parent, delete=False) as f:
        json.dump(record, f)
    Path(f.name).replace(RECEIPT)


def begin(bundle, roster=None):
    publish({"state": "pending"})
    if bundle.exists() or bundle.is_symlink():
        raise ValueError("unit result path must be new")
    tree = current_tree()
    if roster:
        cases = json.loads(roster.read_text())
    else:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "enumeration.json"
            subprocess.run(["xcodebuild", "test", "-project", "ApexAgent.xcodeproj",
                            "-scheme", "ApexAgent", "-testPlan", SUITE, "-destination",
                            "platform=macOS", "-enumerate-tests", "-test-enumeration-style",
                            "flat", "-test-enumeration-format", "json",
                            "-test-enumeration-output-path", str(output)], check=True)
            data = json.loads(output.read_text())
        if data["errors"] or len(data["values"]) != 1 or data["values"][0]["disabledTests"]:
            raise ValueError("incomplete test plan enumeration")
        cases = ["test://com.apple.xcode/ApexAgent/" + t["identifier"]
                 for t in data["values"][0]["enabledTests"]]
    publish(dict(state="running", tree=tree, case_ids=cases, bundle=str(bundle.absolute()),
                 started=time.time()))


def finish(bundle):
    record = json.loads(RECEIPT.read_text())
    if (record["state"] != "running" or record["bundle"] != str(bundle.absolute())
            or not bundle.is_dir() or bundle.is_symlink() or current_tree() != record["tree"]):
        raise ValueError("unit run or tree changed")
    summary = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)]))
    if not (record["started"] <= summary["startTime"] <= summary["finishTime"] <= time.time()
            and summary["result"] == "Passed"):
        raise ValueError("stale or unsuccessful unit result")
    publish(dict(record, state="complete", sha256=digest(bundle)))


if __name__ == "__main__":
    if sys.argv[1] == "begin":
        begin(*map(Path, sys.argv[2:]))
    elif sys.argv[1] == "finish":
        finish(Path(sys.argv[2]))
    else:
        sys.exit("expected begin or finish")
