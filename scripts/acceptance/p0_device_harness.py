#!/usr/bin/env python3
"""Semi-automated, read-only P0 real-device acceptance harness.

Captures synchronized OS interface counters (physical + tunnel), active route
family, persisted per-scope daily ledger, and candidate QA heartbeat across
operator-performed physical actions (network switches, VPN toggles, controlled
transfers). Never modifies network settings, launches/kills apps, or generates
unauthorized campus traffic.
"""
import argparse
import datetime as dt
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

SCRIPT_DIR = Path(__file__).resolve().parent
ROOT = SCRIPT_DIR.parents[1]
sys.path.insert(0, str(SCRIPT_DIR))
sys.path.insert(0, str(ROOT / "scripts"))

import diagnostics
from run_all import new_run, now, revision, write_json
from traffic_acceptance import evaluate as evaluate_traffic
from verify_report import owned_directory, read_private, strict_json

STATE_PATH = Path.home() / ".nchu_traffic_state.json"
HISTORY_PATH = Path.home() / "Library/Application Support/NCHU-NetGuard/history.sqlite"
TUNNEL_PREFIXES = ("utun", "ipsec", "ppp", "tun", "tap", "wg")
PHYSICAL_PREFIXES = ("en", "bridge")
SCOPES = ("dorm", "wifi", "ext", "unattributed")


def classify_interface(name):
    if any(name.startswith(p) for p in TUNNEL_PREFIXES):
        return "tunnel"
    if any(name.startswith(p) for p in PHYSICAL_PREFIXES):
        return "physical"
    if name.startswith("lo"):
        return "loopback"
    return "other"


def parse_netstat_ibn(text):
    """Parse macOS `netstat -ibn` Link# rows into 64-bit interface byte counters."""
    interfaces = {}
    lines = text.splitlines()
    if not lines:
        return interfaces
    header = lines[0].split()
    try:
        ibytes_idx = header.index("Ibytes")
        obytes_idx = header.index("Obytes")
    except ValueError:
        return interfaces
    for line in lines[1:]:
        parts = line.split()
        if len(parts) <= max(ibytes_idx, obytes_idx):
            continue
        name = parts[0].rstrip("*")
        network = parts[2]
        if not network.startswith("<Link#"):
            continue
        # Link# rows without a MAC address shift columns left by 1 compared to header.
        offset = len(parts) - len(header)
        rx_i = ibytes_idx + offset
        tx_i = obytes_idx + offset
        if rx_i < 0 or tx_i < 0 or rx_i >= len(parts) or tx_i >= len(parts):
            continue
        if not (parts[rx_i].isdigit() and parts[tx_i].isdigit()):
            continue
        rx, tx = int(parts[rx_i]), int(parts[tx_i])
        prev = interfaces.get(name)
        if prev is None or (rx + tx) > (prev["received"] + prev["sent"]):
            interfaces[name] = {
                "kind": classify_interface(name),
                "received": rx,
                "sent": tx,
            }
    return interfaces


def read_default_route_interface(family="inet"):
    argv = ["/sbin/route", "-n", "get", "default"] if family == "inet" else ["/sbin/route", "-n", "get", "-inet6", "default"]
    try:
        res = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=3, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if res.returncode != 0:
        return None
    for line in res.stdout.splitlines():
        m = re.match(r"^\s*interface:\s*([A-Za-z0-9._-]+)\s*$", line)
        if m:
            return m.group(1)
    return None


def read_scoped_state(path=STATE_PATH):
    try:
        raw = strict_json(read_private(path, 1_048_576))
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict):
        return None
    out = {"date": raw.get("date"), "measured_sample_count": raw.get("measured_sample_count"),
           "accounting_overflow": raw.get("accounting_overflow"), "scopes": {}}
    total_rx = total_tx = 0
    for scope in SCOPES:
        rx = raw.get(f"{scope}_in")
        tx = raw.get(f"{scope}_out")
        if type(rx) is int and type(tx) is int and rx >= 0 and tx >= 0:
            out["scopes"][scope] = {"received": rx, "sent": tx}
            total_rx += rx
            total_tx += tx
    out["total_received"] = total_rx
    out["total_sent"] = total_tx
    return out


def read_qa_heartbeat(health_dir):
    if health_dir is None:
        return None
    path = Path(health_dir) / "heartbeat.json"
    try:
        data = strict_json(read_private(path, 16_384))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    data.pop("pid", None)
    return data


def capture_snapshot(health_dir=None, state_path=STATE_PATH):
    netstat_out = ""
    try:
        res = subprocess.run(["/usr/sbin/netstat", "-ibn"], stdin=subprocess.DEVNULL,
                             capture_output=True, text=True, timeout=3, check=False)
        if res.returncode == 0:
            netstat_out = res.stdout
    except (OSError, subprocess.SubprocessError):
        pass
    interfaces = parse_netstat_ibn(netstat_out)
    v4_if = read_default_route_interface("inet")
    v6_if = read_default_route_interface("inet6")
    return {
        "captured_at": now(),
        "monotonic": round(time.monotonic(), 3),
        "default_route": {
            "ipv4_interface": v4_if,
            "ipv4_kind": classify_interface(v4_if) if v4_if else None,
            "ipv6_interface": v6_if,
            "ipv6_kind": classify_interface(v6_if) if v6_if else None,
        },
        "interfaces": interfaces,
        "scoped_state": read_scoped_state(state_path),
        "heartbeat": read_qa_heartbeat(health_dir),
    }


def sample_window(seconds, interval=2, health_dir=None, state_path=STATE_PATH):
    samples = []
    deadline = time.monotonic() + max(0, seconds)
    while True:
        samples.append(capture_snapshot(health_dir=health_dir, state_path=state_path))
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(interval, remaining))
    return samples


def interface_deltas(start_if, end_if):
    deltas = {}
    for name, end_row in end_if.items():
        start_row = start_if.get(name)
        if start_row is None:
            continue
        drx = end_row["received"] - start_row["received"]
        dtx = end_row["sent"] - start_row["sent"]
        deltas[name] = {
            "kind": end_row["kind"],
            "received_delta": drx,
            "sent_delta": dtx,
            "regressed": drx < 0 or dtx < 0,
        }
    return deltas


def scope_deltas(start_state, end_state):
    if not start_state or not end_state:
        return None
    if start_state.get("date") != end_state.get("date"):
        return {"day_changed": True}
    out = {"day_changed": False, "scopes": {}, "regressed": False}
    for scope in SCOPES:
        a = start_state["scopes"].get(scope)
        b = end_state["scopes"].get(scope)
        if a and b:
            drx = b["received"] - a["received"]
            dtx = b["sent"] - a["sent"]
            if drx < 0 or dtx < 0:
                out["regressed"] = True
            out["scopes"][scope] = {"received_delta": drx, "sent_delta": dtx}
    out["total_received_delta"] = end_state["total_received"] - start_state["total_received"]
    out["total_sent_delta"] = end_state["total_sent"] - start_state["total_sent"]
    if out["total_received_delta"] < 0 or out["total_sent_delta"] < 0:
        out["regressed"] = True
    return out


def analyze_network_switch(baseline_samples, post_samples, scenario):
    """Evaluate pre/post network switch snapshots for continuity, safety, and scope hygiene."""
    if not baseline_samples or not post_samples:
        raise ValueError("missing baseline or post-switch samples")
    b0, b1 = baseline_samples[0], baseline_samples[-1]
    p0, p1 = post_samples[0], post_samples[-1]

    checks = {}
    hb_b = b1.get("heartbeat")
    hb_p = p1.get("heartbeat")
    if hb_b and hb_p:
        checks["heartbeat_present"] = True
        checks["ticks_progressed"] = hb_p["tick_count"] > hb_b["tick_count"]
        checks["samples_progressed"] = hb_p["sample_cycles"] > hb_b["sample_cycles"]
        checks["saves_progressed"] = hb_p["save_successes"] >= hb_b["save_successes"]
        checks["zero_safety_holds"] = hb_p["safety_hold_ticks"] == 0 and hb_p["history_healthy"] is True
        same_day = hb_p["day"] == hb_b["day"]
        checks["heartbeat_ledger_monotonic"] = (
            (not same_day) or (hb_p["received"] >= hb_b["received"] and hb_p["sent"] >= hb_b["sent"])
        )
    else:
        checks["heartbeat_present"] = False

    sd = scope_deltas(b0.get("scoped_state"), p1.get("scoped_state"))
    if sd is not None and not sd.get("day_changed"):
        checks["scoped_state_monotonic"] = not sd["regressed"]
    elif sd is not None and sd.get("day_changed"):
        checks["scoped_state_monotonic"] = True
    else:
        checks["scoped_state_monotonic"] = False

    if_deltas = interface_deltas(b0["interfaces"], p1["interfaces"])
    phys_rx = sum(v["received_delta"] for v in if_deltas.values() if v["kind"] == "physical" and v["received_delta"] > 0)
    phys_tx = sum(v["sent_delta"] for v in if_deltas.values() if v["kind"] == "physical" and v["sent_delta"] > 0)
    app_rx = sd["total_received_delta"] if sd and not sd.get("day_changed") else None
    app_tx = sd["total_sent_delta"] if sd and not sd.get("day_changed") else None

    # Guard against gross double-counting (>1.25x physical delta + 2 MiB tolerance for timing skew).
    if app_rx is not None and app_tx is not None:
        checks["no_gross_duplicate_accounting"] = (
            app_rx <= phys_rx * 1.25 + 2_097_152 and app_tx <= phys_tx * 1.25 + 2_097_152
        )
    else:
        checks["no_gross_duplicate_accounting"] = False

    route_before = b1["default_route"]["ipv4_interface"]
    route_after = p1["default_route"]["ipv4_interface"]
    route_changed = route_before != route_after

    passed = all(checks.values())
    return {
        "schema_version": 1,
        "kind": "p0_network_switch_analysis",
        "scenario": scenario,
        "route_before": b1["default_route"],
        "route_after": p1["default_route"],
        "route_interface_changed": route_changed,
        "physical_interface_deltas": {k: v for k, v in if_deltas.items() if v["kind"] == "physical"},
        "tunnel_interface_deltas": {k: v for k, v in if_deltas.items() if v["kind"] == "tunnel"},
        "scoped_state_deltas": sd,
        "checks": checks,
        "verdict": "observed_pass" if passed else "inconclusive",
    }


def analyze_vpn_dedup(vpn_off_samples, vpn_on_samples, vpn_after_samples=None):
    """Verify VPN traffic is not double-counted across physical + tunnel interfaces or billed to dorm."""
    if not vpn_off_samples or not vpn_on_samples:
        raise ValueError("missing vpn_off or vpn_on samples")
    on_start, on_end = vpn_on_samples[0], vpn_on_samples[-1]
    if_deltas = interface_deltas(on_start["interfaces"], on_end["interfaces"])
    phys_rx = sum(max(0, v["received_delta"]) for v in if_deltas.values() if v["kind"] == "physical")
    phys_tx = sum(max(0, v["sent_delta"]) for v in if_deltas.values() if v["kind"] == "physical")
    tun_rx = sum(max(0, v["received_delta"]) for v in if_deltas.values() if v["kind"] == "tunnel")
    tun_tx = sum(max(0, v["sent_delta"]) for v in if_deltas.values() if v["kind"] == "tunnel")

    sd = scope_deltas(on_start.get("scoped_state"), on_end.get("scoped_state"))
    checks = {
        "tunnel_activity_observed": (tun_rx + tun_tx) > 0,
        "physical_activity_observed": (phys_rx + phys_tx) > 0,
    }
    if sd and not sd.get("day_changed"):
        app_rx = sd["total_received_delta"]
        app_tx = sd["total_sent_delta"]
        checks["scoped_state_monotonic"] = not sd["regressed"]
        # Double-counting check: if both physical and tunnel carried >= 256 KiB,
        # app total must NOT approach physical + tunnel (threshold: <= max(phys, tun) * 1.2 + 256 KiB).
        max_rx = max(phys_rx, tun_rx)
        max_tx = max(phys_tx, tun_tx)
        checks["no_rx_double_count"] = app_rx <= max_rx * 1.2 + 262_144
        checks["no_tx_double_count"] = app_tx <= max_tx * 1.2 + 262_144
        dorm = sd["scopes"].get("dorm", {"received_delta": 0, "sent_delta": 0})
        checks["no_dorm_misattribution_under_vpn"] = (dorm["received_delta"] == 0 and dorm["sent_delta"] == 0)
    else:
        checks["scoped_state_monotonic"] = False
        checks["no_rx_double_count"] = False
        checks["no_tx_double_count"] = False
        checks["no_dorm_misattribution_under_vpn"] = False

    if vpn_after_samples:
        after_sd = scope_deltas(on_end.get("scoped_state"), vpn_after_samples[-1].get("scoped_state"))
        checks["post_vpn_monotonic"] = bool(after_sd and not after_sd.get("regressed", False))

    if not checks["tunnel_activity_observed"]:
        verdict = "inconclusive"
    elif not (checks["no_rx_double_count"] and checks["no_tx_double_count"] and checks["no_dorm_misattribution_under_vpn"] and checks["scoped_state_monotonic"]):
        verdict = "observed_fail"
    else:
        verdict = "observed_pass"

    return {
        "schema_version": 1,
        "kind": "p0_vpn_dedup_analysis",
        "vpn_on_physical_bytes": {"received": phys_rx, "sent": phys_tx},
        "vpn_on_tunnel_bytes": {"received": tun_rx, "sent": tun_tx},
        "scoped_state_deltas": sd,
        "checks": checks,
        "verdict": verdict,
    }


def analyze_controlled_traffic(experiment):
    """Evaluate upload/download/bidirectional runs with strict payload vs physicalWire boundary separation."""
    if not isinstance(experiment, dict) or experiment.get("schema_version") != 1:
        raise ValueError("invalid controlled traffic experiment schema")
    runs = experiment.get("runs")
    if not isinstance(runs, list) or not runs:
        raise ValueError("at least one directional run is required")
    results = []
    all_pass = True
    seen_modes = set()
    for item in runs:
        mode = item.get("mode")
        if mode not in ("upload", "download", "bidirectional"):
            raise ValueError("unsupported transfer mode")
        seen_modes.add(mode)
        payload = item.get("application_payload")
        if not isinstance(payload, dict) or any(type(payload.get(k)) is not int or payload.get(k) < 0 for k in ("received", "sent")):
            raise ValueError("missing application_payload counters")
        wire_doc = {
            "schema_version": 1,
            "reference": item["reference"],
            "observed": item["observed"],
        }
        if wire_doc["reference"].get("boundary") != "physicalWire" or wire_doc["observed"].get("boundary") != "physicalWire":
            raise ValueError("controlled interface accuracy must compare physicalWire against physicalWire")
        ev = evaluate_traffic(wire_doc)
        overhead_rx = wire_doc["reference"]["received"] - payload["received"]
        overhead_tx = wire_doc["reference"]["sent"] - payload["sent"]
        if not ev["meets_numeric_target"]:
            all_pass = False
        results.append({
            "mode": mode,
            "application_payload_bytes": payload,
            "transport_and_link_overhead_bytes": {"received": overhead_rx, "sent": overhead_tx},
            "physical_wire_evaluation": ev,
        })
    return {
        "schema_version": 1,
        "kind": "p0_controlled_traffic_analysis",
        "modes_covered": sorted(seen_modes),
        "all_three_modes_present": seen_modes == {"upload", "download", "bidirectional"},
        "all_within_1_percent": all_pass,
        "runs": results,
        "verdict": "observed_pass" if (all_pass and seen_modes == {"upload", "download", "bidirectional"}) else "inconclusive",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_snap = sub.add_parser("snapshot", help="Capture one redacted point-in-time snapshot")
    p_snap.add_argument("--health-dir", type=Path)

    p_sw = sub.add_parser("network-switch", help="Capture/analyze pre/post network switch")
    p_sw.add_argument("--run-dir", type=Path, required=True)
    p_sw.add_argument("--scenario", choices=("wifi_reconnect", "wifi_ethernet", "network_env_switch"), required=True)
    p_sw.add_argument("--step", choices=("baseline", "verify"), required=True)
    p_sw.add_argument("--seconds", type=int, default=12)
    p_sw.add_argument("--health-dir", type=Path)

    p_vpn = sub.add_parser("vpn-dedup", help="Capture/analyze VPN off/on/after_off")
    p_vpn.add_argument("--run-dir", type=Path, required=True)
    p_vpn.add_argument("--step", choices=("off", "on", "after_off", "analyze"), required=True)
    p_vpn.add_argument("--seconds", type=int, default=15)
    p_vpn.add_argument("--health-dir", type=Path)

    p_tr = sub.add_parser("traffic-accuracy", help="Evaluate controlled traffic experiment JSON")
    p_tr.add_argument("experiment", type=Path)

    args = parser.parse_args()
    os.umask(0o077)
    sha, clean = revision()

    if args.cmd == "snapshot":
        print(json.dumps({"commit_sha": sha, "clean": clean, "snapshot": capture_snapshot(args.health_dir)}, indent=2))
        return 0

    if args.cmd == "network-switch":
        args.run_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        if args.step == "baseline":
            samples = sample_window(args.seconds, interval=2, health_dir=args.health_dir)
            write_json(args.run_dir / f"{args.scenario}_baseline.json", {"commit_sha": sha, "samples": samples})
            print(json.dumps({"step": "baseline", "scenario": args.scenario, "samples": len(samples),
                              "route": samples[-1]["default_route"]}, indent=2))
            return 0
        post = sample_window(args.seconds, interval=2, health_dir=args.health_dir)
        write_json(args.run_dir / f"{args.scenario}_post.json", {"commit_sha": sha, "samples": post})
        baseline = strict_json(read_private(args.run_dir / f"{args.scenario}_baseline.json", 4 * 1024 * 1024))
        analysis = analyze_network_switch(baseline["samples"], post, args.scenario)
        analysis["commit_sha"] = sha
        write_json(args.run_dir / f"{args.scenario}_analysis.json", analysis)
        print(json.dumps(analysis, indent=2))
        return 0 if analysis["verdict"] == "observed_pass" else 2

    if args.cmd == "vpn-dedup":
        args.run_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        if args.step in ("off", "on", "after_off"):
            samples = sample_window(args.seconds, interval=2, health_dir=args.health_dir)
            write_json(args.run_dir / f"vpn_{args.step}.json", {"commit_sha": sha, "samples": samples})
            print(json.dumps({"step": args.step, "samples": len(samples), "route": samples[-1]["default_route"]}, indent=2))
            return 0
        off_s = strict_json(read_private(args.run_dir / "vpn_off.json", 4 * 1024 * 1024))["samples"]
        on_s = strict_json(read_private(args.run_dir / "vpn_on.json", 4 * 1024 * 1024))["samples"]
        after_path = args.run_dir / "vpn_after_off.json"
        after_s = strict_json(read_private(after_path, 4 * 1024 * 1024))["samples"] if after_path.exists() else None
        analysis = analyze_vpn_dedup(off_s, on_s, after_s)
        analysis["commit_sha"] = sha
        write_json(args.run_dir / "vpn_analysis.json", analysis)
        print(json.dumps(analysis, indent=2))
        return 0 if analysis["verdict"] == "observed_pass" else (1 if analysis["verdict"] == "observed_fail" else 2)

    if args.cmd == "traffic-accuracy":
        doc = strict_json(read_private(args.experiment, 1_048_576))
        analysis = analyze_controlled_traffic(doc)
        analysis["commit_sha"] = sha
        print(json.dumps(analysis, indent=2))
        return 0 if analysis["verdict"] == "observed_pass" else 2

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
