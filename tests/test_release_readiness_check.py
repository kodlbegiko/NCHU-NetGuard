import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import release_readiness_check as readiness


class ReleaseReadinessCheckTests(unittest.TestCase):
    def test_r6_runtime_isolation_passes_on_production_src_and_detects_leak(self):
        real = readiness.check_r6_runtime_isolation(ROOT / "src")
        self.assertTrue(real["passed"], real)
        with tempfile.TemporaryDirectory() as folder:
            src = Path(folder)
            (src / "FakeApp.swift").write_text("let api = ReadOnlyLocalAPI.supportedMethods\n", encoding="utf-8")
            leaked = readiness.check_r6_runtime_isolation(src)
            self.assertFalse(leaked["passed"])
            self.assertIn("FakeApp.swift:ReadOnlyLocalAPI", leaked["unexpected_references"])

    def test_missing_evidence_and_dirty_tree_yield_not_ready(self):
        with tempfile.TemporaryDirectory() as folder:
            fake_root = Path(folder)
            (fake_root / "src").mkdir()
            (fake_root / "test-results").mkdir()
            sha = "b" * 40
            with patch.object(readiness.run_all, "revision", return_value=(sha, False)):
                result = readiness.evaluate_readiness(fake_root, run_isolated_gates=False, expected_sha=sha)
            self.assertEqual(result["verdict"], "NOT READY")
            self.assertFalse(result["release_authorized"])
            self.assertIn("dirty_checkout_or_sha_mismatch", result["blockers"])
            self.assertIn("missing_local_automated_report_for_exact_sha", result["blockers"])
            self.assertIn("missing_168h_soak_for_exact_sha", result["blockers"])
            self.assertIn("missing_manual_session_for_exact_sha", result["blockers"])


if __name__ == "__main__":
    unittest.main()
