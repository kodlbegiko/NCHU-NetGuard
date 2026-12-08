# ADR-0001: Incremental R4.0 Migration with Contract-First `NetGuardCore`

- **Status**: Accepted
- **Date**: 2026-12-08

## Context
The v3.0 baseline concentrates UI, network mutations, process control, and traffic accounting inside a single 2,600-line `src/main.swift` compiled via `swiftc` in `Makefile`. Rewriting the entire app at once carries high regression risk, while continuing to add features to the monolith blocks unit testing and safe refactoring.

## Decision
1. Introduce a Swift 6 `Package.swift` with `NetGuardCore` containing the 8 versioned, `Codable & Sendable` contracts defined in `docs/ROADMAP.md` §8 and a `LegacyStateAdapter` for `~/.nchu_traffic_state.json`.
2. Retain `Makefile` (`make build`, `make install`, `make uninstall`, `make test`) to keep the legacy `NCHUTraffic.app` buildable and testable during incremental migration.
3. Enforce P0/P1 safety invariants (TLS validation, no hardcoded paths/IPs, no `SIGKILL`, opt-in defaults, CLI `--json` contract) via deterministic tests in CI (`.github/workflows/ci.yml`).

## Consequences
- R4.1 (`TrafficEngine`) and subsequent modules can be developed and unit-tested cleanly against `NetGuardCore` contracts without mutating host network settings in CI.
- Legacy users can still build and run `build/NCHUTraffic.app` with P0 hazards mitigated immediately.
