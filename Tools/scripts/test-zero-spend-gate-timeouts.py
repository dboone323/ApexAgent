"""Exercise gate supervision with actual subprocesses and no Xcode or provider."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


INPUTS = Path(__file__).with_name("zero-spend-gate-inputs.py")


class GateTimeoutTests(unittest.TestCase):
    def test_continuous_output_cannot_hide_wall_deadline(self):
        launcher = r"""
import os
os.write(1, b'Test run started\n')
while True:
    os.write(1, b'.' * 8192)
"""
        now = time.monotonic()
        completed = subprocess.run(
            [sys.executable, str(INPUTS), "run", "1", sys.executable, "-c", launcher],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=8, check=False,
        )
        self.assertEqual(completed.returncode, 124, completed.stderr)
        self.assertLess(time.monotonic() - now, 8)
        self.assertIn(b"tests started but did not finish", completed.stderr)

    def test_waits_for_stubborn_descendant_after_launcher_exits(self):
        child = r"""
import os, signal, sys, time
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)
with open(sys.argv[1], 'x') as f:
    f.write(str(os.getpid()))
print('ready', flush=True)
time.sleep(15)
"""
        launcher = r"""
import os, signal, subprocess, sys, time
signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
child = subprocess.Popen([sys.executable, '-c', sys.argv[1], sys.argv[2]], stdout=subprocess.PIPE)
assert child.stdout.readline() == b'ready\n'
print('Test run started', flush=True)
time.sleep(15)
"""
        with tempfile.TemporaryDirectory() as tmp:
            pidfile = str(Path(tmp) / "child")
            completed = subprocess.run(
                [sys.executable, str(INPUTS), "run", "2", sys.executable, "-c", launcher, child, pidfile],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=13, check=False,
            )
            self.assertEqual(completed.returncode, 124, completed.stderr)
            self.assertIn(b"Test run started", completed.stdout)
            pid = int(Path(pidfile).read_text())
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)

    def test_normal_run_preserves_status(self):
        completed = subprocess.run(
            [sys.executable, str(INPUTS), "run", "5", sys.executable, "-c", "print('Test run started')"],
            capture_output=True, timeout=8, check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn(b"Test run started", completed.stdout)


if __name__ == "__main__":
    unittest.main()
