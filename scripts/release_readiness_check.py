#!/usr/bin/env python3
"""Automated v3.0 Stable Release Readiness Check.

Evaluates all v3.0 release gates strictly against exact HEAD SHA without
lowering any threshold or mutating repository/user state. Distinguishes
product-scope Required gates, Deferred/Blocked gates, and Personal vs. Public
distribution requirements. Outputs READY (exit 0) only when zero blockers remain.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/acceptance"))
sys.path.insert(0, str(ROOT / "scripts"))

import manual_session
import run_all
import unattended
import verify_report

# Product-scope gate classification for v3.0 Stable:
# - Required: must be observed_pass in exact-SHA manual ledger (independently reviewed).
# - Deferred/Blocked: out of v3.0 scope; MUST remain blocked (fail-closed if activated).
V3_REQUIRED_MANUAL_GATES = (
    # P0
    "traffic_accuracy",
    "vpn_deduplication",
    "network_switching",
    "dual_stack",
    "provider_accounting",
    "security_review",
    # P1 (soak_168h requires independent review of 168h trends/integrity/gaps)
    "performance_idle",
    "sleep_wake",
    "workflow_identity",
    "accessibility",
    "novice_ux",
    "soak_168h",
)
V3_DEFERRED_BLOCKED_GATES = ("recovery", "extension")
V3_LIFECYCLE_GATE = "lifecycle"

R6_DORMANT_SYMBOLS = (
    "ProviderRegistry",
    "QuotaProvider",
    "PluginManifest",
    "PluginPermissionGate",
    "ReadOnlyLocalAPI",
    "StaticUnavailableProvider",
)
FORBIDDEN_RUNTIME_LISTENERS = (
    "NWListener(",
    "CFSocketCreate(",
    "SMAppService",
    "LaunchDaemons",
)


def check_r6_runtime_isolation(root: Path):
    src_dir = root / "src"
    symbol_hits = []
    service_hits = []
    if src_dir.is_dir():
        for path in sorted(src_dir.rglob("*.swift")):
            text = path.read_text(encoding="utf-8", errors="ignore")
            for sym in R6_DORMANT_SYMBOLS:
                if sym in text:
                    symbol_hits.append(f"{path.name}:{sym}")
            for tok in FORBIDDEN_RUNTIME_LISTENERS:
                if tok in text:
                    service_hits.append(f"{path.name}:{tok}")

    package_path = root / "Package.swift"
    single_executable_ok = True
    no_external_deps_ok = True
    if package_path.is_file():
        pkg = package_path.read_text(encoding="utf-8", errors="ignore")
        executables = re.findall(r"\.executable\s*\(\s*name:\s*\"([^\"]+)\"", pkg)
        single_executable_ok = (executables == ["NCHUTraffic"])
        no_external_deps_ok = ".package(" not in pkg

    passed = (not symbol_hits and not service_hits and single_executable_ok and no_external_deps_ok)
    return {
        "passed": passed,
        "unexpected_r6_references": symbol_hits,
        "unexpected_background_services": service_hits,
        "single_executable_entrypoint": single_executable_ok,
        "zero_external_packages": no_external_deps_ok,
    }


def verify_ci_evidence(ci_data, expected_sha: str):
    if not isinstance(ci_data, dict):
        return {"passed": False, "reason": "missing_or_invalid_ci_evidence"}
    sha = ci_data.get("headSha")
    workflow = ci_data.get("workflowName")
    status = ci_data.get("status")
    conclusion = ci_data.get("conclusion")
    run_id = ci_data.get("databaseId")
    ok = (
        sha == expected_sha
        and workflow == "Foundation CI"
        and status == "completed"
        and conclusion == "success"
        and isinstance(run_id, int)
        and run_id > 0
    )
    return {
        "passed": ok,
        "databaseId": run_id,
        "headSha": sha,
        "status": status,
        "conclusion": conclusion,
        "url": ci_data.get("url"),
    }


def query_github_ci(expected_sha: str, repo: str = "kodlbegiko/NCHU-NetGuard"):
    try:
        res = subprocess.run(
            ["gh", "run", "list", "--repo", repo, "--commit", expected_sha,
             "--limit", "10", "--json", "databaseId,headSha,status,conclusion,workflowName,url"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15, check=False,
        )
        if res.returncode != 0:
            return None
        runs = json.loads(res.stdout)
        for item in runs:
            if item.get("workflowName") == "Foundation CI" and item.get("headSha") == expected_sha:
                if item.get("status") == "completed" and item.get("conclusion") == "success":
                    return item
        return runs[0] if runs else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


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


def check_soak_diagnostics_clean(reviewed: dict):
    soak = (reviewed.get("observations") or {}).get("soak") or {}
    diag = soak.get("periodic_diagnostics") or {}
    reg = soak.get("periodic_regressions") or {}
    resources = diag.get("resources") or {}
    crashes = (resources.get("matching_diagnostic_reports") or {}).get("maximum")
    zombies = (resources.get("zombie_descendants") or {}).get("maximum")
    hist_ok = diag.get("history_validated_samples", 0) >= 1
    reg_ok = reg.get("status") == "recorded_pass"
    no_crashes = crashes == 0
    no_zombies = zombies == 0
    return {
        "passed": bool(hist_ok and reg_ok and no_crashes and no_zombies),
        "history_validated_samples": diag.get("history_validated_samples", 0),
        "matching_diagnostic_reports_max": crashes,
        "zombie_descendants_max": zombies,
        "periodic_regressions_status": reg.get("status"),
    }


def evaluate_readiness(
    root: Path = ROOT,
    *,
    run_isolated_gates: bool = True,
    expected_sha: str | None = None,
    distribution: str = "personal",
    ci_evidence: dict | None = None,
    query_ci: bool = False,
):
    if distribution not in ("personal", "public"):
        raise ValueError("distribution must be 'personal' or 'public'")
    sha, clean = run_all.revision()
    target_sha = expected_sha or sha
    blockers = []
    gates = {}

    # 1. Clean checkout & exact SHA
    checkout_ok = clean and sha == target_sha
    gates["clean_checkout"] = {"passed": checkout_ok, "head_sha": sha, "expected_sha": target_sha, "clean": clean}
    if not checkout_ok:
        blockers.append("dirty_checkout_or_sha_mismatch")

    # 2. Exact-SHA Foundation CI evidence
    ci_payload = ci_evidence if ci_evidence is not None else (query_github_ci(target_sha) if query_ci else None)
    ci_check = verify_ci_evidence(ci_payload, target_sha)
    gates["foundation_ci"] = ci_check
    if not ci_check["passed"]:
        blockers.append("missing_or_failed_foundation_ci_for_exact_sha")

    # 3. Deep R6 dormant runtime isolation
    r6 = check_r6_runtime_isolation(root)
    gates["r6_runtime_isolation"] = r6
    if not r6["passed"]:
        blockers.append("r6_runtime_isolation_violation")

    test_results = root / "test-results"

    # 4. Local automated host acceptance for exact SHA
    local_dir = find_latest_matching_run(test_results, "local-", target_sha, "summary.json")
    if local_dir is None:
        gates["local_automated_acceptance"] = {"passed": False, "reason": "no_report_for_exact_sha"}
        blockers.append("missing_local_automated_report_for_exact_sha")
    else:
        try:
            verified = verify_report.verify(local_dir, target_sha)
            ok = (
                verified["automatic_exit_code"] == 0
                and verified["steps_recorded"] == verified["planned_steps"]
                and all(s["status"] == "pass" for s in verified["step_statuses"])
            )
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

    # 5. Isolated install, lifecycle, QA preflight, and candidate inventory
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

    # 6. Unattended 168h soak + diagnostic cleanliness (manual review also enforced in Gate 7)
    soak_dir = find_latest_matching_run(test_results, "unattended-", target_sha, "summary.json")
    if soak_dir is None:
        gates["unattended_168h_soak"] = {"passed": False, "reason": "no_unattended_run_for_exact_sha"}
        blockers.append("missing_168h_soak_for_exact_sha")
    else:
        try:
            reviewed = unattended.review_completed(soak_dir, target_sha)
            duration_ok = reviewed["status"] == "observations_complete_review_required"
            diag_check = check_soak_diagnostics_clean(reviewed)
            ok = duration_ok and diag_check["passed"]
            gates["unattended_168h_soak"] = {
                "passed": ok,
                "report_dir": soak_dir.name,
                "status": reviewed["status"],
                "diagnostics": diag_check,
                "requires_manual_soak_168h_review": True,
            }
            if not duration_ok:
                blockers.append(f"soak_not_168h_complete:{reviewed['status']}")
            if not diag_check["passed"]:
                blockers.append("soak_diagnostics_or_regressions_unhealthy")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            gates["unattended_168h_soak"] = {"passed": False, "report_dir": soak_dir.name, "reason": type(exc).__name__}
            blockers.append("unattended_soak_invalid_or_incomplete")

    # 7. Scope-aware manual real-device gates for exact SHA
    manual_dir = find_latest_matching_run(test_results, "manual-", target_sha, "ledger.json")
    if manual_dir is None:
        gates["manual_device_gates"] = {"passed": False, "reason": "no_manual_session_for_exact_sha"}
        blockers.append("missing_manual_session_for_exact_sha")
    else:
        try:
            ledger = manual_session.read_ledger(manual_dir)
            verified = manual_session.verify_evidence(manual_dir, ledger)
            by_id = {g["id"]: g["outcome"] for g in ledger["gates"]}
            open_required = [
                f"{gid}:{by_id.get(gid, 'missing')}"
                for gid in V3_REQUIRED_MANUAL_GATES
                if by_id.get(gid) != "observed_pass"
            ]
            deferred_violations = [
                f"{gid}:{by_id.get(gid, 'missing')}"
                for gid in V3_DEFERRED_BLOCKED_GATES
                if by_id.get(gid) != "blocked"
            ]
            lifecycle_state = by_id.get(V3_LIFECYCLE_GATE, "missing")
            lifecycle_ok = (lifecycle_state == "blocked") if distribution == "personal" else (lifecycle_state == "observed_pass")
            ok = (not open_required and not deferred_violations and lifecycle_ok)
            gates["manual_device_gates"] = {
                "passed": ok,
                "session_dir": manual_dir.name,
                "counts": verified["counts"],
                "required_open": open_required,
                "deferred_blocked": {gid: by_id.get(gid) for gid in V3_DEFERRED_BLOCKED_GATES},
                "lifecycle": {"distribution": distribution, "outcome": lifecycle_state, "passed": lifecycle_ok},
            }
            for item in open_required:
                blockers.append(f"required_manual_gate_open:{item}")
            for item in deferred_violations:
                blockers.append(f"deferred_gate_not_blocked:{item}")
            if not lifecycle_ok:
                blockers.append(f"lifecycle_gate_mismatch:{distribution}:{lifecycle_state}")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            gates["manual_device_gates"] = {"passed": False, "reason": type(exc).__name__}
            blockers.append("manual_session_verification_failed")

    # 8. Distribution signing/notarization requirement
    if distribution == "public":
        gates["distribution_signing"] = {
            "passed": False,
            "distribution": "public",
            "reason": "developer_id_signing_notarization_and_spctl_evidence_required",
        }
        blockers.append("public_distribution_signing_and_notarization_required")
    else:
        gates["distribution_signing"] = {
            "passed": True,
            "distribution": "personal",
            "note": "unsigned_personal_candidate_allowed_with_provenance_disclosure",
        }

    ready = len(blockers) == 0
    return {
        "schema_version": 2,
        "kind": "v3_release_readiness_check",
        "commit_sha": target_sha,
        "distribution": distribution,
        "verdict": "READY" if ready else "NOT READY",
        "release_authorized": False,
        "blocker_count": len(blockers),
        "blockers": blockers,
        "gate_policy": {
            "required_manual": list(V3_REQUIRED_MANUAL_GATES),
            "deferred_blocked": list(V3_DEFERRED_BLOCKED_GATES),
            "lifecycle": "isolated_rehearsal_for_personal_live_required_for_public",
        },
        "gates": gates,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected-sha", help="Exact 40-char commit SHA to verify")
    parser.add_argument("--distribution", choices=("personal", "public"), default="personal")
    parser.add_argument("--ci-evidence", type=Path, help="Path to JSON CI run metadata for exact SHA")
    parser.add_argument("--query-github-ci", action="store_true", help="Query GitHub Actions via gh CLI for exact SHA")
    parser.add_argument("--skip-live-gates", action="store_true",
                        help="Skip executing isolated bundle scripts (forces NOT READY)")
    args = parser.parse_args()
    ci_data = json.loads(args.ci_evidence.read_text(encoding="utf-8")) if args.ci_evidence else None
    result = evaluate_readiness(
        ROOT,
        run_isolated_gates=not args.skip_live_gates,
        expected_sha=args.expected_sha,
        distribution=args.distribution,
        ci_evidence=ci_data,
        query_ci=args.query_github_ci,
    )
    print(json.dumps(result, indent=2))
    return 0 if result["verdict"] == "READY" else 2


if __name__ == "__main__":
    raise SystemExit(main())
