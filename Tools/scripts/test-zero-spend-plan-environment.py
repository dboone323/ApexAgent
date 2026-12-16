"""Exercise plan admission with synthetic inputs through the production CLI."""

from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


HELPER = Path(__file__).with_name("zero-spend-gate-inputs.py")
MARKER = "invented-provider-marker"


class PlanEnvironmentTests(unittest.TestCase):
    def run_plan(self, overrides, mode="public-plan"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "fixture-home"
            home.mkdir()
            source, output = root / "source.xctestrun", root / "public.xctestrun"
            targets = [
                {"BlueprintName": name, "EnvironmentVariables": {"APEX_TEST_MODE": "1"}}
                for name in ("ApexAgentTests", "ApexAgentIntelligenceTests", "ApexAgentContainerTests")
            ]
            targets[0].update(overrides)
            source.write_bytes(plistlib.dumps({
                "TestConfigurations": [{"TestTargets": targets}],
                "CodeCoverageBuildableInfos": [{"BlueprintName": "synthetic"}],
            }))
            args = [str(source), str(output), str(home)] if mode == "public-plan" else [str(source)]
            result = subprocess.run(
                [sys.executable, str(HELPER), mode, *args],
                capture_output=True, text=True,
            )
            plan = plistlib.loads(output.read_bytes()) if output.exists() else None
            return result, plan

    def test_rejects_provider_key_without_echoing_value(self):
        overrides = {"TestingEnvironmentVariables": {"GEMINI_API_KEY": MARKER}}
        for mode in ("public-plan", "validate-plan"):
            with self.subTest(mode=mode):
                result, plan = self.run_plan(overrides, mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("disallowed provider environment entry", result.stderr)
                self.assertNotIn(MARKER, result.stdout + result.stderr)
                self.assertIsNone(plan)

    def test_validates_clean_plan_and_rejects_model_override(self):
        accepted, _ = self.run_plan({}, "validate-plan")
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        rejected, _ = self.run_plan({
            "EnvironmentVariables": {"APEX_TEST_MODE": "1", "APEX_MODEL_PROVIDER": "fixture-cloud"},
        }, "validate-plan")
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("disallowed provider environment entry", rejected.stderr)
        self.assertNotIn("fixture-cloud", rejected.stderr)

    def test_preserves_unrelated_values_and_public_overrides(self):
        result, plan = self.run_plan({
            "EnvironmentVariables": {"APEX_TEST_MODE": "1", "CN_UNIT_TESTING": "1"},
            "CommandLineArguments": ["-FixtureOption", "fixture-only"],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        target = plan["TestConfigurations"][0]["TestTargets"][0]
        self.assertEqual(target["EnvironmentVariables"]["CN_UNIT_TESTING"], "1")
        self.assertEqual(target["EnvironmentVariables"]["APEX_MODEL_PROVIDER"], "appleOnDevice")
        self.assertEqual(target["CommandLineArguments"][:2], ["-FixtureOption", "fixture-only"])
        self.assertEqual(target["EnvironmentVariables"]["BRAVE_SEARCH_API_KEY"], "")


if __name__ == "__main__":
    unittest.main()
