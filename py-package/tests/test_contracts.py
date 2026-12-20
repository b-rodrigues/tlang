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

    def test_empty_checks_is_unverified_assumed(self):
        ev = verify_object(object(), {}, node="empty")
        self.assertEqual(ev["status"], "unverified")
        self.assertEqual(ev["authority"], "assumed")
        self.assertEqual(ev["output"]["verification"]["checks"], [])

    def test_non_callable_and_bad_return_type(self):
        ev = verify_object(
            object(),
            {"not_fn": 123, "bad_ret": lambda _: 42},  # type: ignore[dict-item]
            node="edge",
        )
        self.assertEqual(ev["status"], "fail")
        checks = {c["name"]: c for c in ev["output"]["verification"]["checks"]}
        self.assertFalse(checks["not_fn"]["passed"])
        self.assertIn("not callable", checks["not_fn"]["message"])
        self.assertFalse(checks["bad_ret"]["passed"])
        self.assertIn("unsupported type", checks["bad_ret"]["message"])

    def test_contract_embedding_and_installed_package_version(self):
        import importlib.metadata

        first_dist = next(iter(importlib.metadata.distributions()))
        pkg_name = first_dist.metadata["Name"]
        contract_meta = {"schema_version": "1.0", "name": "model_c"}
        ev = verify_object(
            {"ok": True},
            {"ok": lambda o: o["ok"]},
            packages=[pkg_name],
            contract=contract_meta,
        )
        self.assertEqual(ev["output"]["contract"], contract_meta)
        self.assertNotEqual(ev["trust"]["packages"][pkg_name], "unknown")

    def test_read_evidence_rejects_non_object_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "bad.json"
            p.write_text("[1, 2, 3]\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                read_evidence(p)

    def test_verify_object_rejects_non_mapping_checks(self):
        with self.assertRaises(TypeError):
            verify_object(object(), ["not_a_dict"])  # type: ignore[arg-type]


if __name__ == "__main__":
    unittest.main()
