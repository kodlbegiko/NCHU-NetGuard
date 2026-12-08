# NCHU-NetGuard Architecture (R4.0 Foundation)

## Overview
R4.0 introduces an incremental migration architecture: the legacy macOS menu bar app (`src/main.swift` + `src/Resources/popover.html`) and Python CLI (`scripts/traffic_monitor.py`) remain functional while new modular components are built in Swift Package Manager (`Package.swift`) around versioned contracts in `Sources/NetGuardCore/`.

```mermaid
flowchart TD
    LegacyApp["Legacy App (src/main.swift)"] --> LegacyCLI["Python CLI (scripts/traffic_monitor.py --json)"]
    LegacyApp --> StateFile["~/.nchu_traffic_state.json (atomic)"]
    Core["NetGuardCore (Swift 6 Package)"] --> Contracts["8 Versioned Contracts (Codable + Sendable)"]
    Core --> Adapter["LegacyStateAdapter"]
    Adapter --> StateFile
    FutureEngines["R4.1+ Engines (Traffic / Network / Policy / Recovery)"] --> Core
```

## Dependency Direction
- `NetGuardCore` has zero external dependencies (Foundation only).
- All R4.1+ capability modules (`TrafficEngine`, `NetworkEngine`, `PolicyEngine`, `RecoveryEngine`, `CampusProviders`) must depend downward on `NetGuardCore`.
- Presentation layers (SwiftUI / AppKit / CLI) consume snapshots and emit authorized actions; they never own quota or routing business logic.

## Core Contracts (`Sources/NetGuardCore/Contracts.swift`)
1. `TrafficSnapshot` — integer `UInt64` rx/tx bytes, monotonic timestamp, source, freshness.
2. `NetworkSnapshot` — discovered interfaces, IPv4/IPv6, gateway, DNS, VPN flag, reachability.
3. `QuotaProfile` — scope, exact integer byte budgets, reset hour, policy source & verification date.
4. `PolicyDecision` — deterministic severity, allowlisted action kind, reason, priority, authorization & dry-run flags.
5. `NetworkAction` — allowlisted operation with preconditions and postconditions.
6. `RecoverySnapshot` — pre-mutation service order and routes with transaction ID.
7. `ProtectedWorkflow` — opt-in critical workflow descriptor with expiry.
8. `EventRecord` — redacted audit record with schema version, category, and outcome.
