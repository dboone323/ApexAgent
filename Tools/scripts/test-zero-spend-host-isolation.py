"""Verify host filesystem isolation rules generated for the zero-spend Seatbelt profile."""

import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest


HELPER = Path(__file__).with_name("zero-spend-gate-inputs.py")
MODULE = runpy.run_path(str(HELPER))
HOST_CREDENTIAL_SUBPATHS = MODULE["HOST_CREDENTIAL_SUBPATHS"]
build_profile = MODULE["build_profile"]


class HostIsolationProfileTests(unittest.TestCase):
    def test_profile_denies_host_credentials_and_keychains(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            owner_home = root / "owner-home"
            ssh_dir = owner_home / ".ssh"
            ssh_dir.mkdir(parents=True)
            secret_file = ssh_dir / "id_ed25519"
            secret_file.write_text("synthetic-ssh-key")

            gcloud_dir = owner_home / ".config" / "gcloud"
            gcloud_dir.mkdir(parents=True)
            (gcloud_dir / "credentials.db").write_text("synthetic-gcloud")

            profile_text = build_profile(owner_home)
            sb_path = root / "runtime.sb"
            sb_path.write_text(profile_text)

            resolved_home = owner_home.resolve()
            keychain_dir = resolved_home / "Library/Keychains"
            expected_keychain_deny = f"(deny file-read* file-write* (subpath {json.dumps(str(keychain_dir))}))"
            self.assertIn(expected_keychain_deny, profile_text)
            self.assertNotIn("(allow file-read* file-write* (literal", profile_text)
            for relative in HOST_CREDENTIAL_SUBPATHS:
                expected = f"(deny file-read* file-write* (subpath {json.dumps(str(resolved_home / relative))}))"
                self.assertIn(expected, profile_text)
            self.assertIn("(deny network*)", profile_text)
            self.assertIn('(allow network-outbound (remote ip "localhost:*"))', profile_text)

            # Positive control: the same profile must allow unprotected operations,
            # proving the sandbox starts and the denials below are real credential
            # restrictions — not a sandbox-launch/profile error that would make
            # the negative probes pass vacuously.
            control_file = owner_home / "unprotected.txt"
            control_file.write_text("unprotected-content")
            control_read = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(sb_path), "/bin/cat", str(control_file)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(control_read.returncode, 0, "sandbox must start and allow unprotected reads")
            self.assertIn("unprotected-content", control_read.stdout)
            control_write = owner_home / "unprotected-new.txt"
            write_control = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(sb_path), "/usr/bin/touch", str(control_write)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(write_control.returncode, 0, "sandbox must start and allow unprotected writes")
            self.assertTrue(control_write.exists())

            read_attempt = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(sb_path), "/bin/cat", str(secret_file)],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(read_attempt.returncode, 0)
            self.assertNotIn("synthetic-ssh-key", read_attempt.stdout)
            # The failure must be a sandbox denial, not a launch/profile error.
            self.assertTrue(
                any(s in (read_attempt.stderr or "").lower() for s in ("not permitted", "sandbox", "denied")),
                f"read denial should be a sandbox denial, got stderr: {read_attempt.stderr!r}",
            )

            write_attempt = subprocess.run(
                [
                    "/usr/bin/sandbox-exec", "-f", str(sb_path),
                    "/usr/bin/touch", str(gcloud_dir / "new-cred"),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(write_attempt.returncode, 0)
            self.assertFalse((gcloud_dir / "new-cred").exists())

    def test_profile_denies_keychains_by_default_and_allows_exact_path(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            owner_home = root / "owner-home"
            keychain_dir = owner_home / "Library/Keychains"
            keychain_dir.mkdir(parents=True)
            allowed = keychain_dir / "Space.keychain-db"
            allowed.write_text("synthetic-fixture-keychain")
            denied = keychain_dir / "Other.keychain-db"
            denied.write_text("synthetic-other-keychain")

            profile_text = build_profile(owner_home, keychain_allow=[str(allowed)])
            sb_path = root / "runtime.sb"
            sb_path.write_text(profile_text)

            expected_allow = (
                f"(allow file-read* file-write* (literal {json.dumps(str(allowed.resolve()))}))"
            )
            denied_allow = (
                f"(allow file-read* file-write* (literal {json.dumps(str(denied.resolve()))}))"
            )
            self.assertIn(expected_allow, profile_text)
            self.assertNotIn(denied_allow, profile_text)

            allowed_read = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(sb_path), "/bin/cat", str(allowed)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(allowed_read.returncode, 0, "allowlisted keychain path must be readable")
            self.assertIn("synthetic-fixture-keychain", allowed_read.stdout)

            denied_read = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(sb_path), "/bin/cat", str(denied)],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(denied_read.returncode, 0, "non-allowlisted keychain path must be denied")
            self.assertNotIn("synthetic-other-keychain", denied_read.stdout)
            self.assertTrue(
                any(s in (denied_read.stderr or "").lower() for s in ("not permitted", "sandbox", "denied")),
                f"keychain denial should be a sandbox denial, got stderr: {denied_read.stderr!r}",
            )


if __name__ == "__main__":
    unittest.main()
