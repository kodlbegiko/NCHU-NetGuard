import sys
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/acceptance"))
import p0_device_harness as harness


def make_snapshot(rx_en0, tx_en0, rx_utun=0, tx_utun=0, dorm=(0, 0), wifi=(0, 0), ext=(0, 0), unattr=(0, 0),
                  ticks=10, cycles=10, saves=2, safety_holds=0, route_v4="en0", day="2026-12-02"):
    total_rx = dorm[0] + wifi[0] + ext[0] + unattr[0]
    total_tx = dorm[1] + wifi[1] + ext[1] + unattr[1]
    return {
        "captured_at": "2026-12-02T00:00:00+00:00",
        "monotonic": 100.0,
        "default_route": {"ipv4_interface": route_v4, "ipv4_kind": harness.classify_interface(route_v4),
                          "ipv6_interface": None, "ipv6_kind": None},
        "interfaces": {
            "en0": {"kind": "physical", "received": rx_en0, "sent": tx_en0},
            "utun4": {"kind": "tunnel", "received": rx_utun, "sent": tx_utun},
        },
        "scoped_state": {
            "date": day,
            "measured_sample_count": cycles,
            "accounting_overflow": False,
            "scopes": {
                "dorm": {"received": dorm[0], "sent": dorm[1]},
                "wifi": {"received": wifi[0], "sent": wifi[1]},
                "ext": {"received": ext[0], "sent": ext[1]},
                "unattributed": {"received": unattr[0], "sent": unattr[1]},
            },
            "total_received": total_rx,
            "total_sent": total_tx,
        },
        "heartbeat": {
            "tick_count": ticks, "sample_cycles": cycles, "save_successes": saves,
            "safety_hold_ticks": safety_holds, "history_healthy": True,
            "day": day, "received": total_rx, "sent": total_tx,
        },
    }


class P0DeviceHarnessTests(unittest.TestCase):
    def test_parse_netstat_ibn_extracts_physical_and_tunnel_link_rows(self):
        sample = (
            "Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll\n"
            "lo0        16384 <Link#1>                       1000     0     500000     1000     0     500000     0\n"
            "en0        1500  <Link#14>   aa:bb:cc:dd:ee:ff  2000     0    9000000     1500     0    3000000     0\n"
            "en0        1500  192.168.1/24  192.168.1.5      2000     -    9000000     1500     -    3000000     -\n"
            "utun4      1380  <Link#20>                       500     0    1200000      400     0     800000     0\n"
        )
        parsed = harness.parse_netstat_ibn(sample)
        self.assertEqual(parsed["en0"], {"kind": "physical", "received": 9000000, "sent": 3000000})
        self.assertEqual(parsed["utun4"], {"kind": "tunnel", "received": 1200000, "sent": 800000})
        self.assertEqual(parsed["lo0"]["kind"], "loopback")

    def test_network_switch_passes_monotonic_and_rejects_regression_or_safety_hold(self):
        b0 = make_snapshot(1_000_000, 500_000, ext=(100_000, 50_000), ticks=10, cycles=10, saves=2)
        p1 = make_snapshot(2_000_000, 900_000, ext=(1_100_000, 450_000), ticks=30, cycles=30, saves=4, route_v4="en7")
        ok = harness.analyze_network_switch([b0], [p1], "wifi_ethernet")
        self.assertEqual(ok["verdict"], "observed_pass")
        self.assertTrue(ok["route_interface_changed"])

        bad_hold = make_snapshot(2_000_000, 900_000, ext=(1_100_000, 450_000), ticks=30, cycles=30, saves=4, safety_holds=1)
        res_hold = harness.analyze_network_switch([b0], [bad_hold], "wifi_reconnect")
        self.assertEqual(res_hold["verdict"], "inconclusive")
        self.assertFalse(res_hold["checks"]["zero_safety_holds"])

        bad_regress = make_snapshot(2_000_000, 900_000, ext=(50_000, 50_000), ticks=30, cycles=30, saves=4)
        res_reg = harness.analyze_network_switch([b0], [bad_regress], "wifi_reconnect")
        self.assertEqual(res_reg["verdict"], "inconclusive")
        self.assertFalse(res_reg["checks"]["scoped_state_monotonic"])

    def test_vpn_dedup_detects_double_counting_and_dorm_misattribution(self):
        off0 = make_snapshot(1_000_000, 1_000_000, rx_utun=0, tx_utun=0, ext=(100_000, 100_000))
        on0 = make_snapshot(1_000_000, 1_000_000, rx_utun=10_000, tx_utun=10_000, ext=(100_000, 100_000))
        # Clean: 5 MB physical + 4.8 MB tunnel -> app adds ~5 MB to ext (not 9.8 MB, not dorm).
        on1_clean = make_snapshot(6_000_000, 3_000_000, rx_utun=4_810_000, tx_utun=1_910_000, ext=(5_100_000, 2_100_000))
        ok = harness.analyze_vpn_dedup([off0], [on0, on1_clean])
        self.assertEqual(ok["verdict"], "observed_pass")

        # Double-counted: app adds physical + tunnel (~9.8 MB).
        on1_double = make_snapshot(6_000_000, 3_000_000, rx_utun=4_810_000, tx_utun=1_910_000, ext=(9_900_000, 4_000_000))
        dup = harness.analyze_vpn_dedup([off0], [on0, on1_double])
        self.assertEqual(dup["verdict"], "observed_fail")
        self.assertFalse(dup["checks"]["no_rx_double_count"])

        # Misattributed to dorm under VPN.
        on1_dorm = make_snapshot(6_000_000, 3_000_000, rx_utun=4_810_000, tx_utun=1_910_000, dorm=(5_000_000, 2_000_000), ext=(100_000, 100_000))
        dorm_fail = harness.analyze_vpn_dedup([off0], [on0, on1_dorm])
        self.assertEqual(dorm_fail["verdict"], "observed_fail")
        self.assertFalse(dorm_fail["checks"]["no_dorm_misattribution_under_vpn"])

    def test_controlled_traffic_separates_payload_and_wire_and_enforces_1_percent(self):
        def run_item(mode, pay_rx, pay_tx, ref_rx, ref_tx, obs_rx, obs_tx, boundary="physicalWire"):
            return {
                "mode": mode,
                "application_payload": {"received": pay_rx, "sent": pay_tx},
                "reference": {"boundary": boundary, "observation_id": f"obs-{mode}", "interface_id": "nic-1",
                              "source_id": "peer-nic", "complete": True, "received": ref_rx, "sent": ref_tx},
                "observed": {"boundary": boundary, "observation_id": f"obs-{mode}", "interface_id": "nic-1",
                             "source_id": "netguard", "complete": True, "received": obs_rx, "sent": obs_tx},
            }

        exp = {
            "schema_version": 1,
            "runs": [
                run_item("upload", 0, 10_000_000, 150_000, 10_450_000, 150_500, 10_490_000),
                run_item("download", 10_000_000, 0, 10_450_000, 150_000, 10_440_000, 150_200),
                run_item("bidirectional", 5_000_000, 5_000_000, 5_250_000, 5_250_000, 5_260_000, 5_240_000),
            ],
        }
        res = harness.analyze_controlled_traffic(exp)
        self.assertEqual(res["verdict"], "observed_pass")
        self.assertEqual(res["runs"][0]["transport_and_link_overhead_bytes"]["sent"], 450_000)

        # Reject comparing socketPayload against physicalWire.
        bad_boundary = {"schema_version": 1, "runs": [run_item("upload", 0, 1000, 0, 1000, 0, 1000, boundary="socketPayload")]}
        with self.assertRaises(ValueError):
            harness.analyze_controlled_traffic(bad_boundary)


if __name__ == "__main__":
    unittest.main()
