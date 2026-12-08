# AGENTS.md — NCHU-NetGuard Engineering Rules

## Scope & Mission
NCHU-NetGuard is a local-first macOS network monitoring and protection tool. All changes must preserve user consent, reversibility, least privilege, and compliance with campus/ISP policies.

## Mandatory Invariants (R4.0+)
1. **Standard TLS Only (`NG-001`)**: Never disable TLS certificate or hostname verification (`InsecureCertDelegate`, `ssl.CERT_NONE`, `check_hostname = False`). Network/TLS errors must surface `unknown`, never `safe`.
2. **No Hardcoded Identities (`NG-006`)**: Never commit personal `/Users/<name>/...` paths, personal IPs, or fixed gateway fallbacks.
3. **Opt-In Mutations Only (`NG-003`–`NG-005`)**: Destructive or system-mutating features (route changes, service reordering, Wi-Fi failover, process freezing/termination) must default to `false`, check command exit codes, capture a pre-mutation snapshot, and never use `SIGKILL`.
4. **Contract-First Modularity (`NG-010`, `NG-012`)**: New modules depend on `NetGuardCore` versioned `Codable & Sendable` contracts with exact integer `UInt64` bytes. UI must not own business logic.
5. **CI vs. Real-Device Evidence**: CI tests must use mocks/fixtures and never mutate host network settings. Report CI results and real-device validation separately.

## Verification Commands
```bash
make build   # Compiles modular native SwiftUI app bundle (build/NCHU-NetGuard.app)
make test    # Runs Python static safety/CLI contract tests + SwiftPM tests
```
