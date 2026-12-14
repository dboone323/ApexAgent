"""Run with python3 Tools/scripts/test-lint-changed-swift.py -v. Local Git only."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class SwiftLintRange(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("GIT_", "MAKE", "BASE_REF", "HEAD_REF", "LINT_EVENT"))}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        self.git("init", "-q", "-b", "main")
        for name in ["Makefile", ".swiftlint.yml", "Tools/scripts/lint-changed-swift.sh"]:
            path = self.root / name
            path.parent.mkdir(exist_ok=True, parents=True)
            shutil.copy2(Path(__file__).resolve().parents[2] / name, path)
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(
            ["git", "--no-pager", "-c", "user.name=Fixture",
             "-c", "user.email=fixture@users.noreply.github.com", *args],
            cwd=self.root, env=self.env, text=True).strip()

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def change(self, name, indent="\t"):
        (self.root / "ApexAgent").mkdir(exist_ok=True)
        (self.root / "ApexAgent" / name).write_text(indent + "let value = 1\n")

    def lint(self, status, *messages, **env):
        run = subprocess.run(["make", "lint"], cwd=self.root, env={**self.env, **env},
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(self._testMethodName, "make exit", run.returncode, run.stdout, flush=True)
        self.assertEqual(run.returncode, status, run.stdout)
        for message in messages:
            self.assertIn(message, run.stdout)
        if status:
            self.assertNotIn("No changed", run.stdout)

    def test_missing_base_and_valid_empty(self):
        self.change("Changed.swift")
        head = self.commit()
        self.lint(2, "Unavailable base revision: origin/main")
        self.git("update-ref", "refs/remotes/origin/main", head)
        self.lint(0, "No changed .swift files")

    def test_missing_common_history(self):
        other = self.git("commit-tree", "HEAD^{tree}", "-m", "unrelated")
        self.lint(2, "Missing merge base", BASE_REF=other)

    def test_worktree_and_index(self):
        self.change("Clean.swift", "")
        self.lint(0, "No changed", BASE_REF=self.base)
        self.git("add", "ApexAgent/Clean.swift")
        self.lint(0, "Checking 1 changed", "passed lint checks", BASE_REF=self.base)
        self.change("Clean.swift")
        self.lint(2, "Leading tab indentation in ApexAgent/Clean.swift", BASE_REF=self.base)

    def test_multicommit_push(self):
        self.change("First file.swift")
        self.commit()
        self.change("Second.swift")
        head = self.commit()
        self.git("update-ref", "refs/remotes/origin/main", head)
        event = dict(LINT_EVENT="push", HEAD_REF=head, GITHUB_SHA=head)
        self.lint(2, "Checking 2 changed", "in ApexAgent/First file.swift",
                  "in ApexAgent/Second.swift", BASE_REF=self.base, **event)
        self.lint(0, "No changed", BASE_REF=head, **event)
        self.lint(2, "Unavailable base", BASE_REF="0"*40, **event)
        self.lint(2, "Unavailable head", BASE_REF=self.base, **dict(event, HEAD_REF="f"*40))
        self.lint(2, "Push head differs", BASE_REF=self.base, **dict(event, HEAD_REF=self.base))

    def test_pr_merge(self):
        self.git("switch", "-qc", "feature")
        self.change("Feature.swift")
        head = self.commit()
        self.git("switch", "-q", "main")
        self.change("BaseOnly.swift")
        base = self.commit()
        self.git("merge", "-q", "--no-ff", "-m", "merge fixture", "feature")
        event = dict(LINT_EVENT="pull_request", HEAD_REF=head, GITHUB_SHA=self.git("rev-parse", "HEAD"))
        self.lint(2, "Checking 1 changed", "in ApexAgent/Feature.swift", BASE_REF=base, **event)
        self.lint(2, "differ from merge parents", BASE_REF=self.base, **event)
        self.lint(2, "Checkout differs", BASE_REF=base, **dict(event, GITHUB_SHA=head))


if __name__ == "__main__":
    unittest.main()
