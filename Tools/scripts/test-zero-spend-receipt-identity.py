"""Verify raw Xcode case identifiers without changing roster membership."""
from pathlib import Path
import json
import runpy
import unittest

API = runpy.run_path(str(Path(__file__).with_name("verify-zero-spend-receipt.py")))
ids = API["test_ids"]
unique = API["unique_ids"]
equal = API["check_equal"]
check_roster = API["check_roster"]
load_exclusions = API["load_exclusions"]
prefix = "test://com.apple.xcode/ApexAgent/ApexAgentTests/"


def leaf(name, url_name):
    return {
        "nodeType": "Test Case",
        "nodeIdentifier": "Suite/" + name,
        "nodeIdentifierURL": prefix + "Suite/" + url_name,
        "result": "Passed",
    }


def fixture(excluded=()):
    public = set(API["PUBLIC"])
    seatbelt = {
        prefix + "SeatbeltEscapeTests/escapeTestA_writeInsideWorkspaceSucceeds()",
        prefix + "SeatbeltEscapeTests/escapeTestB_writeToHomeDirectoryDenied()",
    }
    ordinary = {
        prefix + "Suite/ordinaryOne()",
        prefix + "Suite/ordinaryTwo()",
        prefix + "Suite/ordinaryThree()",
    }
    excluded = set(excluded)
    canonical = public | seatbelt | ordinary
    observed = {
        "ordinary": ordinary - excluded,
        "seatbelt": seatbelt,
        "public": public,
    }
    return canonical, observed, canonical - excluded


class ReceiptIdentityTests(unittest.TestCase):
    def test_url_spelling_does_not_replace_the_exact_method_identity(self):
        nodes = [leaf("legacyCase()", "legacyCase"), leaf("swiftCase()", "swiftCase()")]
        observed = unique(list(ids(nodes)), "partition")
        expected = {prefix + "Suite/legacyCase()", prefix + "Suite/swiftCase()"}
        equal(observed, expected, "independent roster")

    def test_separate_methods_do_not_collapse(self):
        nodes = [leaf("testOne()", "testOne"), leaf("testOne(_:)","testOne(_:)")]
        self.assertEqual(len(unique(list(ids(nodes)), "partition")), 2)

    def test_mismatched_url_or_missing_declared_case_fails(self):
        with self.assertRaisesRegex(ValueError, "disagree"):
            list(ids([leaf("verified()", "different")]))
        with self.assertRaisesRegex(ValueError, "missing"):
            equal(set(ids([leaf("observed()", "observed")])),
                  {prefix + "Suite/observed()", prefix + "Suite/missing()"}, "roster")

    def test_duplicate_variant_is_rejected(self):
        nodes = [leaf("same()", "same"), leaf("same()", "same()")]
        with self.assertRaisesRegex(ValueError, "duplicate"):
            unique(list(ids(nodes)), "partition")

    def test_missing_method_metadata_is_rejected(self):
        node = leaf("known()", "known")
        del node["nodeIdentifier"]
        with self.assertRaisesRegex(ValueError, "method identifier"):
            list(ids([node]))

    def test_declared_policy_exclusion_is_not_required_and_is_counted(self):
        canonical, observed, merged = fixture({prefix + "Suite/ordinaryThree()"})
        counts = check_roster(canonical, observed, merged,
                             {prefix + "Suite/ordinaryThree()"})
        self.assertEqual(counts["canonical"], 7)
        self.assertEqual(counts["excluded"], 1)
        self.assertEqual(counts["executed"], 6)
        self.assertEqual(counts["ordinary"], 2)

    def test_unexcluded_missing_case_still_fails(self):
        canonical, observed, merged = fixture({prefix + "Suite/ordinaryThree()"})
        with self.assertRaisesRegex(ValueError, "missing"):
            check_roster(canonical, observed, merged)

    def test_policy_exclusion_must_not_execute(self):
        canonical, observed, merged = fixture()
        observed["ordinary"] = observed["ordinary"] | {prefix + "Suite/ordinaryThree()"}
        merged = merged | {prefix + "Suite/ordinaryThree()"}
        with self.assertRaisesRegex(ValueError, "executed"):
            check_roster(canonical, observed, merged, {prefix + "Suite/ordinaryThree()"})

    def test_policy_exclusion_outside_roster_is_rejected(self):
        canonical, observed, merged = fixture()
        with self.assertRaisesRegex(ValueError, "not in canonical roster"):
            check_roster(canonical, observed, merged, {prefix + "Suite/unknown()"})

    def test_default_exclusion_config_names_the_ruling_and_issue(self):
        path = Path(__file__).with_name("zero-spend-default-exclusions.json")
        excluded = load_exclusions(path)
        self.assertEqual(len(excluded), 2)
        self.assertTrue(any("GitHubSpaceConnectorTests/realDeviceFlow" in i for i in excluded))
        self.assertTrue(any("GoogleSpaceConnectorTests/realCallbackAndTokenExchange" in i for i in excluded))
        config = json.loads(path.read_text())
        self.assertIn("#374", config["reason"])
        self.assertIn("opt-in", config["reason"].lower())


if __name__ == "__main__":
    unittest.main()
