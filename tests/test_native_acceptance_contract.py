from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Apps/NetGuardApp"


class NativeAcceptanceContractTests(unittest.TestCase):
    def test_packaged_self_check_is_before_production_startup(self):
        entry = (APP / "NetGuardApp.swift").read_text()
        fixtures = (APP / "NativeFixtureSmoke.swift").read_text()
        installer = (ROOT / "scripts/check_native_install.py").read_text()
        self.assertLess(entry.index('contains("--fixture-smoke")'), entry.index("NSApplication.shared"))
        for side_effect in ("UNUserNotificationCenter", "NetGuardViewModel(", "UserDefaults.standard", "URLSession"):
            self.assertNotIn(side_effect, fixtures)
        self.assertIn("--fixture-smoke", installer)
        self.assertIn("CFFIXED_USER_HOME", installer)

    def test_build_info_is_available_without_launching_monitoring(self):
        entry = (APP / "NetGuardApp.swift").read_text()
        installer = (ROOT / "scripts/check_native_install.py").read_text()
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertLess(entry.index('contains("--build-info")'), entry.index("try LocalInstanceLease"))
        self.assertIn("check_build_identity(install, home, args.expected_commit)", installer)
        self.assertIn('--expected-commit "$GITHUB_SHA"', workflow)

    def test_instance_lease_is_acquired_before_starting_the_app_delegate(self):
        entry = (APP / "NetGuardApp.swift").read_text()
        installer = (ROOT / "scripts/check_native_install.py").read_text()
        self.assertLess(entry.index('contains("--fixture-instance-lease")'), entry.index("NSApplication.shared"))
        self.assertLess(entry.index("try LocalInstanceLease(fileURL: path)"), entry.index("NetGuardAppDelegate()"))
        self.assertIn("withExtendedLifetime((delegate, lease))", entry)
        self.assertIn("NETGUARD_INSTANCE_FIXTURE_BUSY", installer)
        self.assertIn("NETGUARD_INSTANCE_LEASE_OK", installer)

    def test_forecast_explanations_are_not_forced_to_one_line(self):
        dashboard = (APP / "MainDashboardView.swift").read_text()
        forecast = dashboard.split("private func forecastMetric", 1)[1].split("private func anomalyMetric", 1)[0]
        anomaly = dashboard.split("private func anomalyMetric", 1)[1].split("private func metricRow", 1)[0]
        row = dashboard.split("private func metricRow", 1)[1].split("private func tintForAlert", 1)[0]
        self.assertIn("wrapsValue: true", forecast)
        self.assertIn("wrapsValue: true", anomaly)
        self.assertIn(".lineLimit(wrapsValue ? nil : 1)", row)
        self.assertIn(".help(value)", row)

    def test_preview_is_explicit_and_does_not_reuse_threshold_ids(self):
        dashboard = (APP / "MainDashboardView.swift").read_text()
        model = (APP / "NetGuardViewModel.swift").read_text()
        preview = model.split("public func previewQuotaNotice()", 1)[1].split("private func quotaCandidateStillApplies", 1)[0]
        self.assertIn("await viewModel.previewQuotaNotice()", dashboard)
        self.assertIn('id: "quota.v1.preview"', preview)
        self.assertNotIn("recordQuotaNotificationAccepted", preview)
        self.assertNotIn("requestPermission", preview)
