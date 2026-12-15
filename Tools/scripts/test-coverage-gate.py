"""Real make coverage and receipt commands in disposable staged Git trees."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class Coverage(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("GIT_", "COVERAGE_", "MIN_OVERALL_", "MAKE"))}
        self.run_ok("git", "init", "-q")
        self.out = self.root / "runs"
        self.out.mkdir()
        (self.root / ".gitignore").write_text("runs/\n")
        self.helper = "Tools/scripts/coverage_receipt.py"
        (self.root / "Tools/scripts").mkdir(parents=True)
        for name in ("Makefile", "ApexAgent-UnitTests.xctestplan", self.helper,
                     "Tools/scripts/coverage-gate.sh", "Tools/scripts/coverage-gate.py",
                     "Tools/scripts/verify-zero-spend-receipt.py"):
            shutil.copy2(name, self.root / name)
        self.run_ok("git", "add", ".")
        self.tree = self.run_ok("git", "write-tree").strip()
        self.ids = ["test://com.apple.xcode/ApexAgent/" + target + "/Group/test()"
                    for target in ("ApexAgentTests", "ApexAgentIntelligenceTests",
                                   "ApexAgentContainerTests")]
        self.roster = self.out / "roster.json"
        self.roster.write_text(json.dumps(dict(tree=self.tree, case_ids=self.ids)))
        self.export = self.out / "coverage.json"
        self.receipt = Path(str(self.export) + ".receipt.json")
        self.summary = dict(result="Passed", passedTests=3, totalTestCount=3,
                            failedTests=0, expectedFailures=0, skippedTests=0)

    def run_ok(self, *args):
        return subprocess.check_output(args, cwd=self.root, env=self.env, text=True)

    def fixture(self, n, **changes):
        lines = dict(covered=n, count=100, percent=n)
        lines.update(changes)
        self.export.write_text(json.dumps(dict(data=[dict(totals=dict(lines=lines))])))
        self.sign()

    def sign(self, **changes):
        record = dict(tree=self.tree, suite="ApexAgent-UnitTests", summary=self.summary,
                      sha256=hashlib.sha256(self.export.read_bytes()).hexdigest(), case_ids=self.ids)
        record.update(changes)
        self.receipt.write_text(json.dumps(record))

    def cli(self, error=None, minimum="55", native=False):
        env = dict(self.env, MIN_OVERALL_COVERAGE=minimum)
        if not native:
            env.update(COVERAGE_RESULT=str(self.export), COVERAGE_ROSTER=str(self.roster))
        run = subprocess.run(["make", "coverage"], cwd=self.root, env=env,
                             capture_output=True, text=True)
        log = run.stdout + run.stderr
        self.assertEqual(run.returncode == 0, error is None, log)
        self.assertIn(error or "covered=", log)
        if error:
            self.assertIn("Coverage rejected:", log)

    def test_exact_threshold(self):
        for n in (0, 54):
            self.fixture(n)
            self.cli("below minimum")
        self.fixture(55)
        self.cli()
        self.cli("below minimum", "55.000000000000001")
        self.fixture(56)
        self.cli()
        self.cli(minimum="56")
        self.cli("below minimum", "57")

    def test_invalid_values(self):
        for value in (float("nan"), float("inf"), -1, 101, None, True, "55", 54):
            self.fixture(55, percent=value)
            self.cli("invalid or inconsistent")
        self.fixture(100)
        for minimum in ("", "NaN", "Infinity", "-1", "101", "bad"):
            self.cli("Coverage rejected:", minimum)
        for n, total in ((0, 0), (101, 100), (55, 100.0)):
            self.fixture(n, count=total)
            self.cli("invalid line counts", "0")

    def test_missing_and_malformed(self):
        self.cli("No such file")
        self.export.write_text("{}")
        self.cli("No such file")
        self.sign()
        self.cli("'data'")
        self.export.write_text("invalid")
        self.cli("wrong llvm-cov receipt")
        self.sign()
        self.cli("Expecting value")

    def test_incomplete_or_targeted(self):
        self.fixture(100)
        self.sign(case_ids=self.ids[:-1])
        self.cli("case mismatch")
        self.sign(tree="stale")
        self.cli("wrong llvm-cov receipt")
        for change in (dict(result="Failed"), dict(failedTests=1), dict(expectedFailures=1),
                       dict(passedTests=0), dict(totalTestCount=1)):
            self.sign(summary=dict(self.summary, **change))
            self.cli("unsuccessful or incomplete")

    def test_native_pending_replaced_and_stale_same_cases(self):
        bundle = self.out / "ApexAgent-UnitTests.xcresult"
        expected = self.out / "expected-roster.json"
        expected.write_text(json.dumps(self.ids))
        self.run_ok("python3", "-B", self.helper, "begin", str(bundle), str(expected))
        self.cli("incomplete or stale", native=True)
        record = self.out / "coverage.json"
        data = json.loads(record.read_text())
        self.assertEqual(data["case_ids"], self.ids)
        bundle.mkdir()
        record.write_text(json.dumps(dict(data, state="complete", sha256="wrong")))
        self.cli("bundle differs", native=True)
        (self.root / "new-source.swift").write_text("// changed source")
        self.run_ok("git", "add", "new-source.swift")
        self.cli("incomplete or stale", native=True)


if __name__ == "__main__":
    unittest.main()
