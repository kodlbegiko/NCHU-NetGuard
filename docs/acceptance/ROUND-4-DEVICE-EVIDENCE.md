# Round 4 device evidence — 2026-11-26

Source: operator-supplied redacted report, not independently authenticated raw logs.
Tested source: `16e28183bd0af9e582c0023536178f67fa597b0b`, clean at start/end, same revision at end.
Candidate executable SHA-256: `0c6a8e7d5a50fa113795dc1db5efa54971fb12385e9347b7bfa78f1a1ccb364f`.
Reported environment: macOS 27.0.1 / arm64, Mac16,12, Swift 6.4.2, Python 3.14.7.
Independent hosted CI: [#213](https://github.com/kodlbegiko/NCHU-NetGuard/actions/runs/45827107005), completed success at tested source SHA.

## Automated host profile

Reported automatic_exit_code=0, VERIFY_EXIT=0, 12/12 planned steps pass, 11/11 log digests match. Core coverage 4276/4466 (95.75%), inventory complete. Preflight, toolchain, Python/Swift tests, coverage, both builds, both fixture smokes, host compatibility, TCP and UDP observation all pass. Host observation is not independent proof of traffic accounting, IPv6-only operation or VPN deduplication.

## Idle measurements

Operator reports isolated temporary HOME, ten-second settling period, 60-second soak trial then 300-second idle benchmark, no user interaction, zero child processes at beginning/end. Transient child processes are not excluded by endpoint counts.

| Round / tested SHA | 300s mean one-core CPU (%) | Peak RSS (bytes) |
|---|---:|---:|
| 1 / 4cf399a2 | 1.6298 | 88702976 |
| 2 / 26b35717 | 0.9399 | 106971136 |
| 3 / ccb6cc69 | 0.7366 | 60522496 |
| 4 / 16e28183 | 0.2566 | 55410688 |

Thresholds unchanged: CPU strictly below 0.5%, RSS strictly below 80000000 bytes. Round 4 numeric observations meet both. End RSS 55230464 bytes. Five relative-window CPU readings: 0.2815%, 0.2649%, 0.2484%, 0.2484%, 0.2395%; RSS approximately 54.4–55.4 MB across windows; peak reported at 191.2s. 60s short soak CPU 0.2332%, max RSS 60768256 bytes, no reported gaps. Short-window stability is not proof of zero leaks. The required repeated >=300s benchmark, independent provenance review and child-process review remain outstanding. No completed 168h run.

## Manual gate status

Reported ledger verification: 5 evidence files, local_consistency_only_not_authenticity.

| Gate | Priority | Reported outcome |
|---|---|---|
| performance_idle | P1 | observed_pass; repeat and independent review required |
| dual_stack | P0 | inconclusive |
| provider_accounting | P0 | inconclusive |
| security_review | P0 | inconclusive |
| soak_168h | P1 | inconclusive |
| traffic_accuracy | P0 | not_run |
| vpn_deduplication | P0 | not_run |
| network_switching | P0 | not_run |
| sleep_wake | P1 | not_run |
| workflow_identity | P1 | not_run |
| accessibility | P1 | not_run |
| novice_ux | P1 | not_run |
| recovery | P0 | blocked |
| lifecycle | P2 | blocked |
| extension | P2 | blocked |

Totals: 1 observed_pass, 0 observed_fail, 4 inconclusive, 7 not_run, 3 blocked. full_device_acceptance=false, review_status=review_required. No formal parallel unlock or release acceptance. Do not change runtime merely to improve already passing idle metrics; prioritize outstanding P0/P1 implementation and controlled device evidence. Preserve current acceptance thresholds. Repeat the idle measurement for final closure and verify cache invalidation through actual network switching/hotplug; do not activate blocked operations. This record is documentation-only and does not extend tested SHA claims to later source revisions.

---

# Round 5 device evidence — 2026-12-01 / 2026-12-02

Environment: macOS 27.0.1 / arm64 (`Mac16,12`), Apple Swift 6.4.2, Python 3.14.7. All logs remain local and private under `test-results/`; redacted summary metrics only.

## 1. Tested revision `d460470a0af648da33eec7ec5990f0bb5f3f4ebf` (local pass + unattended soak failure retained)

- **Local automated host profile (`test-results/local-2j4rvds9`)**: `automatic_exit_code=0`, `verify_report.py` exit `0`, 12/12 planned steps pass, 11/11 log SHA-256 digests verified. Core line coverage: `4518 / 4706` (`96.01%`), complete inventory. Isolated install (`bundles=2`), isolated lifecycle rehearsal, QA preflight (dual-build 4-tick heartbeat fixture + IPv4/IPv6 TCP/UDP 8192-byte loopback roundtrips), and candidate inventory all passed.
- **Unattended short trial (`test-results/unattended-m5klmvq1`, `--trial-seconds 60`) — FAILED (`inconclusive`)**:
  - Matched candidate variant: `legacy` (`61e3efc706b2b7f1f5a85a519ef4759bbd270ef6d99226dff6d5f98a80c39e24`, version `3.0`).
  - All three 300s idle windows met numeric and functional health targets (`safety_hold_ticks=0`, `visible_ticks_delta=0`):
    - `idle_1` (300.06s): CPU `0.3699%`, max RSS `60,489,728 B`, max gap `5.14s`, 299 measured cycles / 28 saves.
    - `idle_2` (300.08s): CPU `0.3966%`, max RSS `50,249,728 B`, max gap `5.09s`, 299 measured cycles / 28 saves.
    - `idle_3` (300.08s): CPU `0.3666%`, max RSS `50,806,784 B`, max gap `5.09s`, 296 measured cycles / 29 saves, 1 real midnight day transition (`observed_day_transitions=1`, max tick duration `32.5ms`).
  - **Soak failure (retained)**: `soak` aborted at sample 1 (`elapsed_seconds=0.0`) with `failure_code=revision_changed` (`ValueError`), causing `unattended.py --verify` to reject the run as `invalid_or_incomplete_evidence`.
  - **Root cause**: `automatic` compiled Swift tests with `swift test --enable-code-coverage`, producing a coverage-instrumented test binary. When `soak` started, `regression_cycle()` invoked `swift test --skip-build` without `LLVM_PROFILE_FILE`, causing LLVM to emit an untracked `default.profraw` (`188,512 bytes`) in the repository root, which `exact_checkout()` correctly rejected as a dirty working tree.

## 2. Fix and verified rerun `f4f06eafe6d16e993e9e29c4c07099a3cc0d93ef`

- **Fix commit**: `f4f06eafe6d16e993e9e29c4c07099a3cc0d93ef` (`fix(qa): isolate periodic regression LLVM profile output in private scratch dir`).
  - Extended `run_step()` with explicit `env` support and updated `regression_cycle()` to run inside a per-cycle private `tempfile.TemporaryDirectory(prefix="regression-", dir=out)` with `LLVM_PROFILE_FILE=<scratch>/llvm-%p-%m.profraw` and `PYTHONDONTWRITEBYTECODE=1`, cleaning up automatically on exit.
  - Preserved `exact_checkout()` unchanged and made no `.gitignore` changes.
  - Added regression tests compiling and executing a real coverage-instrumented Swift binary (`swiftc -profile-generate -profile-coverage-mapping`) to prove `default.profraw` is not emitted in repo root and scratch directories are removed, plus a real-repo `exact_checkout()` test verifying untracked `default.profraw`, tracked edits, and SHA changes are still rejected (95/95 Python tests pass).
- **Hosted CI**: Foundation CI [#46688154311](https://github.com/kodlbegiko/NCHU-NetGuard/actions/runs/46688154311) for `f4f06eafe6d16e993e9e29c4c07099a3cc0d93ef` (first attempt cancelled at 15m runner queue timeout with 0 steps executed; rerun requested).
- **Fresh unattended short trial (`test-results/unattended-qdpctyjr`, `--trial-seconds 60`) — VERIFIED `short_trial_only`**:
  - Zero prior idle measurements reused. Clean git working tree before and after, zero `default.profraw`, zero leftover `regression-*` scratch directories.
  - Candidate inventory: `legacy` (`61e3efc706b2b7f1f5a85a519ef4759bbd270ef6d99226dff6d5f98a80c39e24`, `3.0`), `module` (`202144f0115e8d5ae39d81a3d18d460642efe32f4751e7a409e98fa77f6ab150`, `3.0`); matched variant: `legacy`.
  - Automated host profile: 12/12 pass, 11/11 log digests verified; isolated install, isolated lifecycle, and QA preflight (dual heartbeat + IPv4/IPv6 TCP/UDP loopback) all pass.
  - Three 300s idle windows (all `numeric_target_met_review_required`, `safety_hold_ticks=0`, `visible_ticks_delta=0`):
    - `idle_1` (300.09s): CPU `0.3932%`, max RSS `60,588,032 B`, max gap `5.08s`, 298 measured cycles / 27 saves.
    - `idle_2` (300.10s): CPU `0.3865%`, max RSS `57,311,232 B`, max gap `5.11s`, 301 measured cycles / 29 saves.
    - `idle_3` (300.07s): CPU `0.3633%`, max RSS `50,528,256 B`, max gap `5.09s`, 298 measured cycles / 28 saves.
  - 60s soak (`short_trial_only`): elapsed `60.08s`, 2 samples, CPU `0.3828%`, max RSS `50,282,496 B`, 62 measured cycles / 5 saves, `safety_hold_ticks=0`.
  - Periodic regressions: `1 cycle / 2 steps` (`make test` + `swift test --skip-build`), `status=recorded_pass`, log digests verified.
  - Periodic diagnostics: `open_descriptors=4`, `descendant_count=0`, `zombie_descendants=0`, `physical_footprint_bytes=16,794,560`, `matching_diagnostic_reports=0`, `thread_rows=unavailable`, SQLite `history_validated_samples=1`, `database_bytes=20,480`.
  - Independent verification (`unattended.py --verify test-results/unattended-qdpctyjr --expected-sha f4f06eafe6d16e993e9e29c4c07099a3cc0d93ef`): verified `status=short_trial_only`, `full_device_acceptance=false`, `release_authorized=false` (exit code `2` as expected for short trial).
  - Remaining evidence gaps explicitly preserved: `independent_physical_traffic`, `provider_accounting`, `real_network_switching`, `real_sleep_wake`, `normal_mode_idle_performance`, `manual_accessibility_and_ux`, `independent_security_review`, `authorized_live_recovery_and_lifecycle`, `actual_energy_and_leak_analysis`, `resource_thread_rows_incomplete`. No 168h soak or release approval granted.
