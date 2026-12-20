import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from tlang import read_evidence, verify_object, write_evidence


class TestContracts(unittest.TestCase):
    def test_verify_object_pass_and_trust(self):
        ev = verify_object(
            {"coef": [1.0, 2.0]},
            {
                "has_coef": lambda o: "coef" in o,
                "two_params": lambda o: {
                    "passed": len(o["coef"]) == 2,
                    "message": "expected 2 coefficients",
                    "expected": 2,
                    "actual": len(o["coef"]),
                },
            },
            node="fit_py",
            packages=["nonexistent-tlang-test-pkg"],
        )
        self.assertEqual(ev["schema_version"], "1.0")
        self.assertEqual(ev["node"], "fit_py")
        self.assertEqual(ev["status"], "pass")
        self.assertEqual(ev["authority"], "runtime_verified")
        self.assertEqual(ev["trust"]["runtime"], "Python")
        self.assertEqual(ev["trust"]["packages"]["nonexistent-tlang-test-pkg"], "unknown")
        self.assertEqual(len(ev["output"]["verification"]["checks"]), 2)

    def test_verify_object_failure_and_exception(self):
        def boom(_obj):
            raise RuntimeError("broken")

        ev = verify_object(
            object(),
            {"ok": lambda _: True, "boom": boom},
            node="m",
            policy="warn",
        )
        self.assertEqual(ev["status"], "fail")
        self.assertEqual(ev["policy"], "warn")
        self.assertEqual(ev["authority"], "runtime_verified")
        self.assertIn("RuntimeError: broken", ev["output"]["verification"]["checks"][1]["message"])

    def test_verify_object_assume_skips_checks(self):
        called = False

        def check(_obj):
            nonlocal called
            called = True
            return False

        ev = verify_object(object(), {"c": check}, policy="assume")
        self.assertFalse(called)
        self.assertEqual(ev["status"], "unverified")
        self.assertEqual(ev["authority"], "assumed")
        self.assertEqual(ev["output"]["verification"]["checks"], [])

    def test_verify_object_invalid_policy(self):
        with self.assertRaises(ValueError):
            verify_object(object(), {}, policy="bogus")

    def test_write_and_read_evidence_roundtrip(self):
        ev = verify_object([1, 2, 3], {"non_empty": lambda o: len(o) > 0}, node="n")
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "evidence.json"
            write_evidence(ev, p)
            loaded = read_evidence(p)
        self.assertEqual(loaded, ev)


if __name__ == "__main__":
    unittest.main()
