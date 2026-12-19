import plistlib
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1] / "Apps/NetGuardApp"


class WiFiIdentityContractTests(unittest.TestCase):
    def test_native_bundle_declares_purpose_without_coordinate_collection(self):
        with (ROOT / "Info.plist").open("rb") as file:
            info = plistlib.load(file)
        self.assertIn("Wi-Fi", info["NSLocationUsageDescription"])
        self.assertIn("Wi-Fi", info["NSLocationWhenInUseUsageDescription"])
        source = (ROOT / "WiFiIdentityPermission.swift").read_text(encoding="utf-8")
        self.assertNotIn("startUpdatingLocation", source)
        self.assertNotIn("requestLocation()", source)

    def test_location_request_is_wired_to_explicit_popover_action(self):
        model = (ROOT / "NetGuardViewModel.swift").read_text(encoding="utf-8")
        app = (ROOT / "NetGuardApp.swift").read_text(encoding="utf-8")
        popover = (ROOT / "MenuBarContentView.swift").read_text(encoding="utf-8")
        self.assertEqual(model.count("wifiIdentityPermission?.request()"), 1)
        self.assertIn("func requestWiFiIdentityAccess()", model)
        self.assertIn("viewModel.requestWiFiIdentityAccess()", popover)
        self.assertNotIn("requestWiFiIdentityAccess", app)
