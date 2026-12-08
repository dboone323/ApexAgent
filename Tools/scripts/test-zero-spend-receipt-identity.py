"""Verify raw Xcode case identifiers without changing roster membership."""
from pathlib import Path
import runpy
import unittest

API = runpy.run_path(str(Path(__file__).with_name("verify-zero-spend-receipt.py")))
ids = API["test_ids"]
unique = API["unique_ids"]
equal = API["check_equal"]
prefix = "test://com.apple.xcode/ApexAgent/ApexAgentTests/"


def leaf(name, url_name):
    return {
        "nodeType": "Test Case",
        "nodeIdentifier": "Suite/" + name,
        "nodeIdentifierURL": prefix + "Suite/" + url_name,
        "result": "Passed",
    }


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


if __name__ == "__main__":
    unittest.main()
