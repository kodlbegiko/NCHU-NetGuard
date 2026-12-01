#!/usr/bin/env python3
"""Automated v3.0 Stable Release Readiness Check.

Evaluates all v3.0 release gates strictly against exact HEAD SHA without
lowering any threshold or mutating repository/user state. Outputs READY only
when zero blockers remain; otherwise outputs NOT READY (exit code 2).
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/acceptance"))
sys.path.insert(0, str(ROOT / "scripts"))

import manual_session
import run_all
import unattended
import verify_report

R6_DORMANT_SYMBOLS = (
    "ProviderRegistry",
    "QuotaProvider",
    "PluginManifest",
    "PluginPermissionGate",
    "ReadOnlyLocalAPI",
    "StaticUnavailableProvider",
)


def check_r6_runtime_isolation(src_dir: Path):
    hits = []
    for path in sorted(src_dir.rglob("*.swift")):
        text = path.read_text(encoding="utf-8", errors="ignore")
        for sym in R6_DORMANT_SYMBOLS:
            if sym in text:
                hits.append(f"{path.name}:{sym}")
    return {"passed": not hits, "unexpected_references": hits}


def find_latest_matching_run(test_results: Path, prefix: str, expected_sha: str, summary_name: str):
    if not test_results.is_dir():
        return None
    candidates = sorted(
        (p for p in test_results.iterdir() if p.is_dir() and p.name.startswith(prefix)),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    for folder in candidates:
        summary = folder / summary_name
        if not summary.is_file():
            continue
        try:
            data = json.loads(summary.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if data.get("commit_sha") == expected_sha:
            return folder
    return None


def evaluate_readiness(root: Path = ROOT, *, run_isolated_gates: bool = True, expected_sha: str | None = None):
    sha, clean = run_all.revision()
    target_sha = expected_sha or sha
    blockers = []
    gates = {}

    # 1. Clean checkout & exact SHA
    checkout_ok = clean and sha == target_sha
    gates["clean_checkout"] = {"passed": checkout_ok, "head_sha": sha, "expected_sha": target_sha, "clean": clean}
    if not checkout_ok:
        blockers.append("dirty_checkout_or_sha_mismatch")

    # 2. R6 dormant runtime isolation in src/
    r6 = check_r6_runtime_isolation(root / "src")
    gates["r6_runtime_isolation"] = r6
    if not r6["passed"]:
        blockers.append("r6_symbols_referenced_in_app_runtime")

    test_results = root / "test-results"

    # 3. Local automated host acceptance for exact SHA
    local_dir = find_latest_matching_run(test_results, "local-", target_sha, "summary.json")
    if local_dir is None:
        gates["local_automated_acceptance"] = {"passed": False, "reason": "no_report_for_exact_sha"}
        blockers.append("missing_local_automated_report_for_exact_sha")
    else:
        try:
            verified = verify_report.verify(local_dir, target_sha)
            ok = (verified["automatic_exit_code"] == 0 and
                  verified["steps_recorded"] == verified["planned_steps"] and
                  all(s["status"] == "pass" for s in verified["step_statuses"]))
            gates["local_automated_acceptance"] = {
                "passed": ok,
                "report_dir": local_dir.name,
                "steps_recorded": verified["steps_recorded"],
                "verified_log_digests": verified["verified_log_digests"],
            }
            if not ok:
                blockers.append("local_automated_acceptance_incomplete_or_failed")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            gates["local_automated_acceptance"] = {"passed": False, "reason": type(exc).__name__}
            blockers.append("local_automated_report_verification_failed")

    # 4. Isolated install, lifecycle, QA preflight, and candidate inventory
    if run_isolated_gates:
        iso_results = {}
        commands = (
            ("isolated_install", [sys.executable, "scripts/verify_install_candidate.py",
                                  "--app", "build/NCHUTraffic.app", "--app", "build/module/NCHUTraffic.app"]),
            ("isolated_lifecycle", [sys.executable, "scripts/verify_lifecycle_candidate.py",
                                    "--app", "build/NCHUTraffic.app"]),
            ("qa_preflight", [sys.executable, "scripts/acceptance/qa_preflight.py",
                              "--app", "build/NCHUTraffic.app", "--app", "build/module/NCHUTraffic.app"]),
            ("candidate_inventory", [sys.executable, "scripts/candidate_inventory.py",
                                     "--expected-sha", target_sha]),
        )
        all_iso = True
        for name, argv in commands:
            res = subprocess.run(argv, cwd=root, stdin=subprocess.DEVNULL, capture_output=True, timeout=60, check=False)
            ok = res.returncode == 0
            iso_results[name] = {"passed": ok, "exit_code": res.returncode}
            if not ok:
                all_iso = False
                blockers.append(f"isolated_gate_failed:{name}")
        gates["isolated_release_gates"] = {"passed": all_iso, "checks": iso_results}
    else:
        gates["isolated_release_gates"] = {"passed": False, "reason": "skipped_by_flag"}
        blockers.append("isolated_release_gates_not_executed")

    # 5. Unattended 168h soak for exact SHA
    soak_dir = find_latest_matching_run(test_results, "unattended-", target_sha, "summary.json")
    if soak_dir is None:
        gates["unattended_168h_soak"] = {"passed": False, "reason": "no_unattended_run_for_exact_sha"}
        blockers.append("missing_168h_soak_for_exact_sha")
    else:
        try:
            reviewed = unattended.review_completed(soak_dir, target_sha)
            ok = reviewed["status"] == "observations_complete_review_required"
            gates["unattended_168h_soak"] = {"passed": ok, "report_dir": soak_dir.name, "status": reviewed["status"]}
            if not ok:
                blockers.append(f"soak_not_168h_complete:{reviewed['status']}")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            gates["unattended_168h_soak"] = {"passed": False, "report_dir": soak_dir.name, "reason": type(exc).__name__}
            blockers.append("unattended_soak_invalid_or_incomplete")

    # 6. Manual real-device gates for exact SHA
    manual_dir = find_latest_matching_run(test_results, "manual-", target_sha, "ledger.json")
    if manual_dir is None:
        gates["manual_device_gates"] = {"passed": False, "reason": "no_manual_session_for_exact_sha"}
        blockers.append("missing_manual_session_for_exact_sha")
    else:
        try:
            ledger = manual_session.read_ledger(manual_dir)
            verified = manual_session.verify_evidence(manual_dir, ledger)
            open_gates = [
                f"{g['id']}:{g['outcome']}"
                for g in ledger["gates"]
                if g["outcome"] != "observed_pass"
            ]
            ok = len(open_gates) == 0
            gates["manual_device_gates"] = {
                "passed": ok,
                "session_dir": manual_dir.name,
                "counts": verified["counts"],
                "open_gates": open_gates,
            }
            for item in open_gates:
                blockers.append(f"manual_gate_open:{item}")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            gates["manual_device_gates"] = {"passed": False, "reason": type(exc).__name__}
            blockers.append("manual_session_verification_failed")

    ready = len(blockers) == 0
    return {
        "schema_version": 1,
        "kind": "v3_release_readiness_check",
        "commit_sha": target_sha,
        "verdict": "READY" if ready else "NOT READY",
        "release_authorized": False,
        "blocker_count": len(blockers),
        "blockers": blockers,
        "gates": gates,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected-sha", help="Exact 40-char commit SHA to verify")
    parser.add_argument("--skip-live-gates", action="store_true",
                        help="Skip executing isolated bundle scripts (forces NOT READY)")
    args = parser.parse_args()
    result = evaluate_readiness(ROOT, run_isolated_gates=not args.skip_live_gates, expected_sha=args.expected_sha)
    print(json.dumps(result, indent=2))
    return 0 if result["verdict"] == "READY" else 2


if __name__ == "__main__":
    raise SystemExit(main())
