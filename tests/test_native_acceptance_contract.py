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

    def test_preview_is_explicit_and_does_not_reuse_threshold_ids(self):
        dashboard = (APP / "MainDashboardView.swift").read_text()
        model = (APP / "NetGuardViewModel.swift").read_text()
        preview = model.split("public func previewQuotaNotice()", 1)[1].split("private func quotaCandidateStillApplies", 1)[0]
        self.assertIn("await viewModel.previewQuotaNotice()", dashboard)
        self.assertIn('id: "quota.v1.preview"', preview)
        self.assertNotIn("recordQuotaNotificationAccepted", preview)
        self.assertNotIn("requestPermission", preview)
