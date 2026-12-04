import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/acceptance"))
import run_all
import unattended as runner


class UnattendedTests(unittest.TestCase):
    def test_clock_gap_and_cpu_rollback_rejected(self):
        a = dict(elapsed_seconds=0, wall_elapsed_seconds=0, cpu_seconds_delta=0, rss_bytes=1024)
        b = dict(a, elapsed_seconds=60, wall_elapsed_seconds=60, cpu_seconds_delta=1)
        self.assertEqual(runner.validate_transition(a, b, 75), 60)
        for invalid in (dict(b, wall_elapsed_seconds=80), dict(b, elapsed_seconds=0),
                        dict(b, cpu_seconds_delta=-1), dict(b, rss_bytes=True)):
            with self.assertRaises(ValueError):
                runner.validate_transition(a, invalid, 75)

    def test_report_recomputes_short_soak_and_rejects_tampering(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            rows = [dict(elapsed_seconds=t, wall_elapsed_seconds=t, cpu_seconds_delta=t/100,
                         rss_bytes=1024) for t in (0, 60)]
            raw = ("\n".join(json.dumps(r) for r in rows) + "\n").encode()
            log = out / "soak.jsonl"
            log.write_bytes(raw)
            log.chmod(0o600)
            report = dict(status="short_trial_only", samples=2, elapsed_seconds=60,
                          requested_seconds=60, interval_seconds=60, max_gap_seconds=60,
                          max_rss_bytes=1024, sha256=hashlib.sha256(raw).hexdigest())
            runner.write_json(out / "soak.json", report)
            self.assertEqual(runner.observation_evidence(out, "soak", 60, 60)["status"], "short_trial_only")
            with self.assertRaises(ValueError):
                runner.observation_evidence(out, "soak", runner.TARGET, 60)
            report["elapsed_seconds"] = 600
            runner.write_json(out / "soak.json", report)
            with self.assertRaises(ValueError):
                runner.observation_evidence(out, "soak", 60, 60)
            log.write_bytes(raw + b"tampered")
            with self.assertRaises(ValueError):
                runner.observation_evidence(out, "soak", 60, 60)

    def test_identity_rejects_unmatched_bundle(self):
        identity = ("/fixture/NCHUTraffic.app/Contents/MacOS/NCHUTraffic", "start")
        with patch.object(runner, "sample", return_value=(identity, 1, 0, 100)), \
                patch.object(runner, "describe", return_value={"sha256":"different"}):
            with self.assertRaises(ValueError):
                runner.identity_of(123, {"bundles":{"legacy":{"sha256":"expected"}}})

    @unittest.skipUnless(sys.platform == "darwin", "isolated app staging uses Darwin exclusive publication")
    def test_isolated_candidate_uses_separate_preferences_and_exact_executable(self):
        import plistlib

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            source = root / "build/NCHUTraffic.app"
            for relative, contents in {
                "Contents/MacOS/NCHUTraffic": b"candidate executable",
                "Contents/Resources/traffic_monitor.py": b"# fixture",
                "Contents/Resources/popover.html": b"<p>fixture</p>",
                "Contents/Info.plist": plistlib.dumps({
                    "CFBundleExecutable": "NCHUTraffic",
                    "CFBundleIdentifier": runner.BUNDLE_ID,
                    "CFBundlePackageType": "APPL",
                    "CFBundleShortVersionString": "3.0",
                }),
            }.items():
                path = source / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(contents)
            executable = Path("Contents/MacOS/NCHUTraffic")
            (source / executable).chmod(0o700)
            approved = runner.describe(source)
            out = root / "unattended-test"
            out.mkdir(mode=0o700)

            with patch.object(runner, "ROOT", root):
                isolation = runner.stage_isolated(out, {"bundles": {"legacy": approved}})

            bundle = out / "isolated/NCHUTraffic.app"
            self.assertEqual((bundle / executable).read_bytes(), (source / executable).read_bytes())
            self.assertEqual(runner.describe(source), approved)
            with self.assertRaises(ValueError):
                runner.describe(bundle)
            self.assertEqual(runner.scoped_description(bundle, isolation), isolation["bundle"])
            self.assertEqual((out / "home").stat().st_mode & 0o777, 0o700)
            self.assertFalse(list((out / "home").iterdir()))

            identity = (str(bundle / executable), "start")
            with patch.object(runner, "sample", return_value=(identity, 1, 0, 100)):
                result = runner.identity_of(123, {"bundles": {"legacy": approved}},
                                            out=out, isolation=isolation)
                self.assertEqual(result[3], ["legacy"])
                with self.assertRaises(ValueError):
                    runner.identity_of(123, {"bundles": {"legacy": approved}},
                                       out=root, isolation=isolation)

    def test_fixture_timing_retains_management_viewport_metric(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            logs = root / "automatic/logs"
            logs.mkdir(parents=True)
            timing = {name: {"construction_ms": 30, "layout_ms": 1}
                      for name in ("Smoke · Quick panel", "Smoke · Settings", "Smoke · Management", "Smoke · History")}
            timing["Smoke · Management"]["first_viewport_sections"] = 7

            def write():
                for name in ("legacy", "module"):
                    path = logs / (name + "_smoke.log")
                    path.write_text("NETGUARD_FIXTURE_TIMING " + json.dumps(timing) + "\n")
                    path.chmod(0o600)

            write()
            metrics = runner.fixture_timing(root)["variants"]
            self.assertEqual(metrics["legacy"]["Smoke · Management"]["first_viewport_sections"], 7)
            self.assertEqual(metrics["module"], metrics["legacy"])
            timing["Smoke · Management"]["first_viewport_sections"] = True
            write()
            with self.assertRaises(ValueError):
                runner.fixture_timing(root)

    def test_incomplete_report_never_becomes_complete(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            (out / "logs").mkdir(mode=0o700)
            runner.write_json(out / "summary.json", {"schema_version": 2, "kind": "unattended_acceptance",
                "commit_sha": "a"*40, "full_device_acceptance": False, "release_authorized": False,
                "started_at": runner.now(), "status": "observations_complete_review_required"})
            with self.assertRaises((ValueError, KeyError)):
                runner.review_completed(out, "a"*40)

    def healthy(self, ticks=10, day="2026-11-28", received=100):
        return dict(schema_version=1, wall_seconds=100, tick_count=ticks,
                    sample_cycles=ticks, measured_cycles=ticks-1, save_successes=1,
                    max_tick_gap_seconds=1.1, max_tick_duration_seconds=.01,
                    max_sample_age_seconds=.02, max_save_gap_seconds=11,
                    safety_hold_ticks=0, visible_ticks=0, ui_visible=False, sample_age_seconds=.01, save_age_seconds=2,
                    day=day, received=received, sent=20,
                    sleeping=False, clock_held=False, persistence_blocked=False,
                    accounting_overflow=False, history_healthy=True,
                    busy_seconds={"route":0, "apps":0, "ping":0, "provider":0, "dns":0},
                    max_busy_seconds={"route":0, "apps":0, "ping":0, "provider":0, "dns":0})

    def test_heartbeat_rejects_stale_or_stalled_function_and_safety_holds(self):
        h = self.healthy()
        self.assertEqual(runner.validate_health(h, 105), h)
        for bad in (dict(h, sample_age_seconds=6), dict(h, save_age_seconds=31),
                    dict(h, persistence_blocked=True), dict(h, max_tick_gap_seconds=16),
                    dict(h, max_save_gap_seconds=31), dict(h, safety_hold_ticks=1),
                    dict(h, max_busy_seconds={"route":61, "apps":0, "ping":0, "provider":0, "dns":0}),
                    dict(h, busy_seconds={"route":61, "apps":0, "ping":0, "provider":0, "dns":0}),
                    dict(h, measured_cycles=11), dict(h, day="2026-02-30")):
            with self.assertRaises(ValueError):
                runner.validate_health(bad, 105)
        with self.assertRaises(ValueError):
            runner.validate_health(h, 116)

    def test_health_transition_and_rollover(self):
        a = dict(elapsed_seconds=0, health=self.healthy())
        b = dict(elapsed_seconds=60, health=dict(self.healthy(70), save_successes=7, wall_seconds=160))
        runner.health_transition(a, b)
        with self.assertRaises(ValueError):
            runner.health_transition(a, dict(b, health=a["health"]))
        with self.assertRaises(ValueError):
            runner.health_transition(a, dict(b, health=dict(b["health"], received=99)))
        new_day = dict(b, health=dict(b["health"], day="2026-11-29", received=0))
        runner.health_transition(a, new_day)
        self.assertEqual(runner.health_summary([a,new_day])["observed_day_transitions"], 1)

    def test_missing_periodic_regression_never_passes(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            runner.write_json(out / "regressions.json", [])
            with self.assertRaises(ValueError):
                runner.review_regressions(out, 60)

    def test_regression_cycle_isolates_llvm_profile_and_cleans_scratch(self):
        if shutil.which("swiftc") is None:
            self.skipTest("swiftc unavailable")
        root_profraw = ROOT / "default.profraw"
        existed_before = root_profraw.exists()
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            out = base / "run"
            out.mkdir(mode=0o700)
            (out / "logs").mkdir(mode=0o700)
            src = base / "cov_probe.swift"
            binary = base / "cov_probe"
            src.write_text('print("COV_PROBE_OK")\n', encoding="utf-8")
            subprocess.run(
                ["swiftc", "-profile-generate", "-profile-coverage-mapping", str(src), "-o", str(binary)],
                check=True, capture_output=True, timeout=60,
            )
            # First prove the instrumented binary emits default.profraw when LLVM_PROFILE_FILE is unset.
            unisolated = base / "unisolated"
            unisolated.mkdir(mode=0o700)
            clean_env = {k: v for k, v in os.environ.items() if k != "LLVM_PROFILE_FILE"}
            subprocess.run([str(binary)], cwd=unisolated, env=clean_env, check=True, capture_output=True, timeout=30)
            self.assertTrue((unisolated / "default.profraw").is_file())

            # Now run through regression_cycle (which executes with cwd=ROOT) and verify isolation & cleanup.
            commands = (
                ("python", [sys.executable, "-c",
                            'import os; assert os.environ.get("PYTHONDONTWRITEBYTECODE") == "1"; '
                            'p = os.environ.get("LLVM_PROFILE_FILE", ""); '
                            'assert "regression-" in p and p.endswith(".profraw")'], 30),
                ("swift", [str(binary)], 30),
            )
            sha = "a" * 40
            with patch.object(runner, "REGRESSION_COMMANDS", commands), \
                    patch.object(runner, "revision", return_value=(sha, True)):
                rows = runner.regression_cycle(out, 0, sha)
            self.assertEqual([r["status"] for r in rows], ["pass", "pass"])
            self.assertEqual(root_profraw.exists(), existed_before)
            self.assertEqual(list(out.glob("regression-*")), [])
            self.assertEqual(list(out.rglob("*.profraw")), [])

    def test_exact_checkout_detects_revision_change_and_dirty_tree(self):
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            git_env = {**os.environ, "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                       "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"}
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True, env=git_env)
            (repo / "tracked.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "add", "tracked.txt"], cwd=repo, check=True, env=git_env)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, check=True, env=git_env)
            sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            with patch.object(run_all, "ROOT", repo):
                runner.exact_checkout(sha)
                with self.assertRaises(ValueError):
                    runner.exact_checkout("0" * 40)

                # Untracked default.profraw must still be detected as dirty.
                (repo / "default.profraw").write_bytes(b"profraw")
                with self.assertRaises(ValueError):
                    runner.exact_checkout(sha)
                (repo / "default.profraw").unlink()
                runner.exact_checkout(sha)

                # Modified tracked file must also be detected as dirty.
                (repo / "tracked.txt").write_text("v2\n", encoding="utf-8")
                with self.assertRaises(ValueError):
                    runner.exact_checkout(sha)
                (repo / "tracked.txt").write_text("v1\n", encoding="utf-8")

                # New commit changes HEAD SHA and must be rejected for the original SHA.
                (repo / "tracked.txt").write_text("v2\n", encoding="utf-8")
                subprocess.run(["git", "commit", "-q", "-am", "second"], cwd=repo, check=True, env=git_env)
                with self.assertRaises(ValueError):
                    runner.exact_checkout(sha)
