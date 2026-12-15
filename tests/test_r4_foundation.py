#!/usr/bin/env python3
"""Deterministic R4.0 Foundation safety and contract tests for NCHU-NetGuard."""

import json
import os
import re
import ssl
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SWIFT_MAIN = REPO_ROOT / "src" / "main.swift"
PY_CLI = REPO_ROOT / "scripts" / "traffic_monitor.py"
MAKEFILE = REPO_ROOT / "Makefile"

sys.path.insert(0, str(REPO_ROOT / "scripts"))
import traffic_monitor  # noqa: E402


class TestStaticSafetyChecks(unittest.TestCase):
    """Ensure P0/P1 static hazards identified in R4.0 audit remain eliminated."""

    def _all_swift_sources(self):
        files = []
        for root_name in ("src", "Sources", "Apps"):
            root = REPO_ROOT / root_name
            if root.exists():
                files.extend(sorted(root.rglob("*.swift")))
        return files

    def test_no_insecure_tls_bypass(self):
        py_src = PY_CLI.read_text(encoding="utf-8")
        self.assertNotIn("CERT_NONE", py_src)
        self.assertNotIn("check_hostname = False", py_src)
        for sf in self._all_swift_sources():
            text = sf.read_text(encoding="utf-8")
            self.assertNotIn("InsecureCertDelegate", text, msg=f"Found in {sf}")

    def test_no_hardcoded_personal_paths_or_personal_ips(self):
        py_src = PY_CLI.read_text(encoding="utf-8")
        self.assertNotRegex(py_src, r"/Users/[A-Za-z0-9._-]+/")
        self.assertNotIn("140.120.251.121", py_src)
        for sf in self._all_swift_sources():
            text = sf.read_text(encoding="utf-8")
            self.assertNotRegex(text, r"/Users/[A-Za-z0-9._-]+/", msg=f"Found personal path in {sf}")
            self.assertNotIn("140.120.251.126", text, msg=f"Found personal gateway in {sf}")

    def test_no_sigkill_process_termination(self):
        for sf in self._all_swift_sources():
            text = sf.read_text(encoding="utf-8")
            self.assertNotRegex(text, r"kill\([^)]*SIGKILL", msg=f"Found SIGKILL in {sf}")

    def test_destructive_automations_default_off(self):
        swift_src = SWIFT_MAIN.read_text(encoding="utf-8")
        expected_defaults = [
            "var isLidGuardEnabled: Bool = false",
            "var isIdleGuardEnabled: Bool = false",
            "var isAutoWifiFailoverEnabled: Bool = false",
            "var isSplitRoutingEnabled: Bool = false",
            "var isSpeedAutoSwitchEnabled: Bool = false",
            "var isP2PShieldAutoKillEnabled: Bool = false",
        ]
        for line in expected_defaults:
            self.assertIn(line, swift_src)

        vm_src = (REPO_ROOT / "Apps" / "NetGuardApp" / "NetGuardViewModel.swift").read_text(encoding="utf-8")
        for line in (
            "public var autoFailoverEnabled: Bool = false",
            "public var splitRoutingEnabled: Bool = false",
            "public var lidGuardEnabled: Bool = false",
            "public var p2pAutoTerminateEnabled: Bool = false",
        ):
            self.assertIn(line, vm_src)
        self.assertNotIn('"140.120.1.2"', vm_src)
        self.assertIn("maxEventLogSize", vm_src)

    def test_modular_swift_uses_bounded_subprocess_only(self):
        for root_name in ("Sources", "Apps"):
            root = REPO_ROOT / root_name
            if not root.exists():
                continue
            for sf in sorted(root.rglob("*.swift")):
                if sf.name == "BoundedSubprocess.swift":
                    continue
                text = sf.read_text(encoding="utf-8")
                self.assertNotIn("Process()", text, msg=f"Unbounded Process() in {sf}; use BoundedSubprocess.run")

    def test_makefile_has_install_uninstall_test_targets(self):
        mk = MAKEFILE.read_text(encoding="utf-8")
        for target in ("build:", "install:", "uninstall:", "test:"):
            self.assertIn(target, mk)
        self.assertIn("scripts/traffic_monitor.py", mk)


class TestCLITLSAndContract(unittest.TestCase):
    """Verify NG-001 (TLS unknown state) and NG-007 (--json contract)."""

    def test_tls_error_returns_unknown_not_safe(self):
        with mock.patch(
            "urllib.request.urlopen",
            side_effect=ssl.SSLCertVerificationError(1, "certificate verify failed"),
        ):
            res = traffic_monitor.get_top100_data("140.120.1.100")

        self.assertEqual(res["status"], "unknown")
        self.assertFalse(res["in_top1000"])
        self.assertIn("tls_error", res["error"])

    def test_non_dorm_ip_skips_top100_query(self):
        with mock.patch("urllib.request.urlopen") as mocked:
            res = traffic_monitor.get_top100_data("192.168.1.50")
            mocked.assert_not_called()
        self.assertEqual(res["status"], "skipped")
        self.assertFalse(res["in_top1000"])

    def test_cli_json_flag_outputs_valid_versioned_contract(self):
        proc = subprocess.run(
            [sys.executable, str(PY_CLI), "--json"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertEqual(payload.get("schema_version"), "1.0")
        for key in (
            "date",
            "iface",
            "ip",
            "is_dorm",
            "total_quota",
            "dl_quota",
            "ul_quota",
            "used_total",
            "used_dl",
            "used_ul",
            "top100",
        ):
            self.assertIn(key, payload)
        self.assertIn("status", payload["top100"])

    def test_legacy_snapshot_isolated_and_no_fabricated_speed(self):
        legacy_src = SWIFT_MAIN.read_text(encoding="utf-8")
        # L1: Legacy must use its own isolated snapshot filename, never modular's .nchu_network_snapshot.json
        self.assertNotIn('".nchu_network_snapshot.json"', legacy_src)
        self.assertIn('".nchu_network_snapshot_legacy.json"', legacy_src)
        # L3: Legacy must not auto-trigger curl burst on high ping or fabricate 22.8 Mbps
        self.assertNotIn("measuredMbps = 22.8", legacy_src)
        self.assertNotIn("runSpeedBurst || pingVal > 85.0", legacy_src)

        # R5.0: NetGuardViewModel must default dryRunOnly = true and automationAuthorized = false,
        # reset tracker on delete-all, and never fabricate fallback probe latency
        vm_src = (REPO_ROOT / "Apps" / "NetGuardApp" / "NetGuardViewModel.swift").read_text(encoding="utf-8")
        self.assertIn("public var dryRunOnly: Bool = true", vm_src)
        self.assertIn("public var automationAuthorized: Bool = false", vm_src)
        self.assertIn("tracker.resetAll()", vm_src)
        self.assertNotIn("latencyMs: 15.0", vm_src)
        # A1/A2/A4: Real power/idle signals, lidGuardEnabled consumer, and no inverted workflow isEmpty guard
        self.assertIn("AppleClamshellState", vm_src)
        self.assertIn("secondsSinceLastEventType", vm_src)
        self.assertIn("if lidGuardEnabled && rec == .recommendPauseBackgroundTraffic", vm_src)
        self.assertNotIn("activeProtectedWorkflowNames.isEmpty ||", vm_src)
        # N1/N2: Shared executionModeLabel in MenuBar and CGDisplayIsBuiltin for clamshell external monitor
        self.assertIn("CGDisplayIsBuiltin", vm_src)
        self.assertNotIn("NSScreen.screens.count > 1", vm_src)
        menubar_src = (REPO_ROOT / "Apps" / "NetGuardApp" / "MenuBarContentView.swift").read_text(encoding="utf-8")
        self.assertIn("viewModel.executionModeLabel", menubar_src)
        # Audit regression guards: secondary NIC uses tracker.summaries(), snapshot check uses lstat,
        # provider requests capture request-time identity, and polling loop is non-blocking
        self.assertIn("tracker.summaries().values", vm_src)
        self.assertIn("lstat(snapPath", vm_src)
        self.assertIn("guard localIPv4 == reqIP", vm_src)
        self.assertIn("isProviderRefreshInFlight", vm_src)


if __name__ == "__main__":
    unittest.main()
