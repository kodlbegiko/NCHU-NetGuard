import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import release_readiness_check as readiness


def _make_manual_ledger(sha: str, *, overrides: dict | None = None):
    overrides = overrides or {}
    gates = []
    for gid in readiness.run_all.MANUAL_IDS:
        if gid in overrides:
            outcome = overrides[gid]
        elif gid in readiness.V3_REQUIRED_MANUAL_GATES:
            outcome = "observed_pass"
        else:
            outcome = "blocked"
        gates.append({
            "id": gid,
            "outcome": outcome,
            "observed_at": "2026-12-02T00:00:00+00:00" if outcome != "blocked" else None,
            "evidence_sha256": [],
            "note": "",
        })
    return {
        "schema_version": 1,
        "kind": "manual_device_evidence",
        "commit_sha": sha,
        "environment": {"os_version": "27.0.1", "architecture": "arm64", "hardware_model": "Mac16,12"},
        "gates": gates,
        "review_status": "review_required",
    }


def _make_clean_soak_review(status="observations_complete_review_required", crashes=0, zombies=0, hist_samples=1, reg="recorded_pass"):
    return {
        "status": status,
        "observations": {
            "soak": {
                "periodic_diagnostics": {
                    "history_validated_samples": hist_samples,
                    "resources": {
                        "matching_diagnostic_reports": {"maximum": crashes},
                        "zombie_descendants": {"maximum": zombies},
                    },
                },
                "periodic_regressions": {"status": reg},
            }
        },
    }


class ReleaseReadinessCheckTests(unittest.TestCase):
    def _setup_passing_root(self, folder: str, sha: str, manual_overrides: dict | None = None):
        root = Path(folder)
        (root / "src").mkdir()
        (root / "src/main.swift").write_text("import Foundation\n", encoding="utf-8")
        (root / "Package.swift").write_text('.executable(name: "NCHUTraffic", targets: ["NetGuardApp"])\n', encoding="utf-8")
        tr = root / "test-results"
        tr.mkdir(mode=0o700)

        local_dir = tr / "local-pass1"
        local_dir.mkdir(mode=0o700)
        (local_dir / "summary.json").write_text(json.dumps({"commit_sha": sha}), encoding="utf-8")

        soak_dir = tr / "unattended-pass1"
        soak_dir.mkdir(mode=0o700)
        (soak_dir / "summary.json").write_text(json.dumps({"commit_sha": sha}), encoding="utf-8")

        manual_dir = tr / "manual-pass1"
        manual_dir.mkdir(mode=0o700)
        (manual_dir / "evidence").mkdir(mode=0o700)
        ledger = _make_manual_ledger(sha, overrides=manual_overrides)
        (manual_dir / "ledger.json").write_text(json.dumps(ledger), encoding="utf-8")
        return root, ledger

    def test_r6_runtime_isolation_passes_on_production_repo_and_detects_leaks(self):
        real = readiness.check_r6_runtime_isolation(ROOT)
        self.assertTrue(real["passed"], real)
        with tempfile.TemporaryDirectory() as folder:
            fake = Path(folder)
            (fake / "src").mkdir()
            (fake / "src/FakeApp.swift").write_text("let api = ReadOnlyLocalAPI.supportedMethods\nlet l = NWListener(\n", encoding="utf-8")
            (fake / "Package.swift").write_text('.executable(name: "NCHUTraffic", targets: ["A"])\n.executable(name: "ExtraDaemon", targets: ["B"])\n', encoding="utf-8")
            leaked = readiness.check_r6_runtime_isolation(fake)
            self.assertFalse(leaked["passed"])
            self.assertIn("FakeApp.swift:ReadOnlyLocalAPI", leaked["unexpected_r6_references"])
            self.assertIn("FakeApp.swift:NWListener(", leaked["unexpected_background_services"])
            self.assertFalse(leaked["single_executable_entrypoint"])

    def test_positive_all_required_gates_passing_outputs_ready_without_deadlock(self):
        sha = "a" * 40
        ci_ok = {"databaseId": 12345, "headSha": sha, "workflowName": "Foundation CI",
                 "status": "completed", "conclusion": "success", "url": "https://example/run/12345"}
        local_ok = {"automatic_exit_code": 0, "steps_recorded": 12, "planned_steps": 12,
                    "verified_log_digests": 11, "step_statuses": [{"id": f"s{i}", "status": "pass"} for i in range(12)]}
        proc_ok = MagicMock(returncode=0)

        with tempfile.TemporaryDirectory() as folder:
            root, ledger = self._setup_passing_root(folder, sha)
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review()), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=ledger), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {"observed_pass": 12, "blocked": 3}}):
                result = readiness.evaluate_readiness(root, run_isolated_gates=True, expected_sha=sha,
                                                      distribution="personal", ci_evidence=ci_ok)
            self.assertEqual(result["verdict"], "READY", result)
            self.assertEqual(result["blocker_count"], 0)
            self.assertEqual(result["blockers"], [])

    def test_negative_missing_ci_wrong_sha_or_unreviewed_soak_yields_not_ready(self):
        sha = "a" * 40
        ci_ok = {"databaseId": 12345, "headSha": sha, "workflowName": "Foundation CI",
                 "status": "completed", "conclusion": "success"}
        local_ok = {"automatic_exit_code": 0, "steps_recorded": 12, "planned_steps": 12,
                    "verified_log_digests": 11, "step_statuses": [{"id": "s0", "status": "pass"}]}
        proc_ok = MagicMock(returncode=0)

        with tempfile.TemporaryDirectory() as folder:
            root, ledger = self._setup_passing_root(folder, sha)
            # 1. Missing CI -> NOT READY
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review()), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=ledger), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {}}):
                no_ci = readiness.evaluate_readiness(root, expected_sha=sha, ci_evidence=None)
            self.assertEqual(no_ci["verdict"], "NOT READY")
            self.assertIn("missing_or_failed_foundation_ci_for_exact_sha", no_ci["blockers"])

            # 2. Wrong SHA CI -> NOT READY
            wrong_ci = dict(ci_ok, headSha="f" * 40)
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review()), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=ledger), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {}}):
                bad_ci = readiness.evaluate_readiness(root, expected_sha=sha, ci_evidence=wrong_ci)
            self.assertEqual(bad_ci["verdict"], "NOT READY")
            self.assertIn("missing_or_failed_foundation_ci_for_exact_sha", bad_ci["blockers"])

            # 3. 168h soak complete but crash report > 0 -> NOT READY
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review(crashes=1)), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=ledger), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {}}):
                bad_soak = readiness.evaluate_readiness(root, expected_sha=sha, ci_evidence=ci_ok)
            self.assertEqual(bad_soak["verdict"], "NOT READY")
            self.assertIn("soak_diagnostics_or_regressions_unhealthy", bad_soak["blockers"])

            # 4. 168h soak complete, but manual soak_168h not reviewed -> NOT READY
            unreviewed = _make_manual_ledger(sha, overrides={"soak_168h": "inconclusive"})
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review()), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=unreviewed), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {}}):
                no_review = readiness.evaluate_readiness(root, expected_sha=sha, ci_evidence=ci_ok)
            self.assertEqual(no_review["verdict"], "NOT READY")
            self.assertIn("required_manual_gate_open:soak_168h:inconclusive", no_review["blockers"])

            # 5. Public distribution requires signing + live lifecycle -> NOT READY
            with patch.object(readiness.run_all, "revision", return_value=(sha, True)), \
                    patch.object(readiness.verify_report, "verify", return_value=local_ok), \
                    patch.object(readiness.subprocess, "run", return_value=proc_ok), \
                    patch.object(readiness.unattended, "review_completed", return_value=_make_clean_soak_review()), \
                    patch.object(readiness.manual_session, "read_ledger", return_value=ledger), \
                    patch.object(readiness.manual_session, "verify_evidence", return_value={"counts": {}}):
                pub = readiness.evaluate_readiness(root, expected_sha=sha, distribution="public", ci_evidence=ci_ok)
            self.assertEqual(pub["verdict"], "NOT READY")
            self.assertIn("public_distribution_signing_and_notarization_required", pub["blockers"])
            self.assertIn("lifecycle_gate_mismatch:public:blocked", pub["blockers"])


if __name__ == "__main__":
    unittest.main()
