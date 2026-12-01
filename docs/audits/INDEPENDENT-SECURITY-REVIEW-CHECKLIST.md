# Independent Security Review Checklist (P0: `security_review`)

This checklist separates **automated CI/device security checks** (already passing on `fix/r4-closure-integration`) from **independent human/external security review** (still required before `security_review` can move from `inconclusive` to `observed_pass`). Automated test passes never substitute for independent review.

## 1. Transport & Negative TLS
- [x] **Automated baseline**: `ProviderModuleTests`, `test_foundation.py`, and `test_security_negative_tls.py` verify real loopback self-signed certificate rejection (`tls_error`), HTTP 302 downgrade redirect rejection (`redirect_rejected`), absence of legacy insecure HTTP submission URLs (`apply.php` removed), and zero TLS-bypass / `shell=True` tokens across `src/`, `Sources/`, and `scripts/`.
- [ ] **Independent review required**:
  - [ ] Verify `URLSession` / Python HTTPS client rejects self-signed, expired, wrong-hostname, and downgraded-TLS certificates against a controlled negative TLS test endpoint (no `allowsAnyHTTPSCertificate` / `verify=False` bypasses).
  - [ ] Verify redirects to non-HTTPS or cross-origin hosts are rejected or fail closed without leaking host identity.
  - [ ] Verify response size caps prevent memory exhaustion on chunked/unbounded responses.

## 2. Permissions & Privilege Boundaries
- [ ] **Automated baseline**: All local acceptance runners, install/lifecycle scripts, and app storage use `0o700` directories / `0o600` files, non-root execution, and zero `sudo` / privileged helper activation.
- [ ] **Independent review required**:
  - [ ] Confirm no code path elevates privileges, activates `NEFilterDataProvider` / system extensions, or mutates system network configuration (`recovery` and `extension` remain strictly blocked).
  - [ ] Review login-item plist creation/removal (`LoginItemConfiguration`) for exact executable matching and non-destructive preservation of foreign plists.

## 3. Subprocess Allowlists & Environment Isolation
- [ ] **Automated baseline**: `test_module_boundaries.py` and `test_foundation.py` enforce `ProbeRunner` as the sole core process launcher with strict command/argument allowlists (`route`, `ipconfig`, `nettop`, `ps`, bundled Python `-I`) and constrained environments; `unattended.py` isolates `LLVM_PROFILE_FILE` and `PYTHONDONTWRITEBYTECODE=1`.
- [ ] **Independent review required**:
  - [ ] Audit every `Process` / `subprocess` call site across `src/`, `Sources/`, and `scripts/` for shell injection, argument injection (leading `-`), PATH hijacking, and unbounded stdout/stderr buffering.
  - [ ] Verify child process group cleanup on timeout/cancellation leaves zero orphaned/zombie processes.

## 4. Filesystem Races, Aliases (`NOFOLLOW`) & Atomic Publication
- [ ] **Automated baseline**: `HistoryBundleTests`, `HistoryStoreTests`, `RecoveryJournalStoreTests`, `test_install_bundle.py`, and `test_lifecycle_candidate.py` verify descriptor-relative `O_NOFOLLOW`, `renameatx_np(RENAME_EXCL)`, exact-byte CAS, fsync, and rejection of symlinks/hardlinks/foreign owners.
- [ ] **Independent review required**:
  - [ ] Review TOCTOU windows in ancestor directory traversal (same-user non-cooperating process threat model documented in `HISTORY-FILE-WRITE-SAFETY.md`).
  - [ ] Review post-publication parent-directory fsync failure handling and verify no silent overwrite fallback exists.

## 5. SQLite Database Integrity & Snapshots
- [ ] **Automated baseline**: `HistoryStoreTests`, `HistoryBackupTests`, `test_acceptance_diagnostics.py`, and live `unattended-qdpctyjr` (`history_validated_samples=1`) verify `PRAGMA trusted_schema=OFF`, `query_only=ON`, exact table/column/trigger inventory, `quick_check`, `foreign_key_check`, printable-ASCII identity bytes, and single deferred read snapshots.
- [ ] **Independent review required**:
  - [ ] Review schema v2 → v3 migration transaction rollback under corrupt sibling/zero-scope rows and disk-full conditions.
  - [ ] Review sidecar (`-wal`/`-shm`/`-journal`) handling to confirm live sidecars are never forcefully opened or repaired by read-only inspectors.

## 6. Input Validation & Parsing Hardening
- [ ] **Automated baseline**: `test_ranking_parser.py`, `test_foundation.py`, `TrafficModuleTests`, and `ContractCompatibilityTests` cover strict HTML row/cell structure, duplicate JSON keys, non-finite floats, 64-bit counter ceilings, malformed interface/generation metadata, and process name control-character stripping.
- [ ] **Independent review required**:
  - [ ] Fuzz/adversarially test the Swift and Python parsers for algorithmic complexity (ReDoS, deeply nested HTML/JSON) and cross-language parser divergence.

## 7. Privacy & Redaction
- [ ] **Automated baseline**: `unattended.py`, `verify_report.py`, `diagnostics.py`, and `p0_device_harness.py` strip PIDs, raw IPs, SSIDs, MAC addresses, command lines, and usernames from redacted evidence summaries; `test-results/` is mode `0o700` and gitignored.
- [ ] **Independent review required**:
  - [ ] Inspect raw private logs and redacted reports side-by-side to confirm zero unintended PII/network-identity leakage into shareable artifacts or crash diagnostics.
