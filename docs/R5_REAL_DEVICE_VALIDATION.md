# R5.0 Real-Device Validation & Benchmark Report

> Date: 2026-12-15
> Hardware: `Mac16,12` (Apple M4, `arm64`)
> OS: macOS `27.0.1` (Build `26A434`)
> Policy: CI evidence and real-device evidence are reported separately per `AGENTS.md` and `docs/ROADMAP.md` §9.

---

## 1. CI / Automated Test Evidence

- **Python Static Safety & CLI Contract Suite (`tests/test_r4_foundation.py`)**: **10 / 10 passed**
  - Standard OS TLS enforced (`NG-001`), zero `InsecureCertDelegate` / `CERT_NONE`.
  - Zero hardcoded personal paths (`/Users/<name>/`), personal IPs, or `"140.120.1.2"` fallback (`NG-006`).
  - Zero `SIGKILL`, zero unbounded bare `Process()` outside `BoundedSubprocess.swift`.
  - Default-off safety invariants verified (`dryRunOnly = true`, `automationAuthorized = false`, all mutation toggles `false`).
  - Legacy snapshot isolation (`.nchu_network_snapshot_legacy.json`) and no fabricated speed bursts.
- **SwiftPM Modular Test Suite (`swift test`)**: **43 / 43 passed** across 6 test targets (`NetGuardCoreTests`, `TrafficEngineTests`, `RecoveryEngineTests`, `NetworkEngineTests`, `AutomationTests`, `ObservabilityTests`), including:
  - `QuotaReconciler` `ProviderListingState` (`.exact` vs `.notListed` vs `.unavailable`): verifies Top 1000 absence never turns `.unknown`/`.stale` local state into green `.normal`.
  - `NCHUHTMLParser.parseBlocklist` fail-closed verification: rejects arbitrary HTTP 200 error/portal HTML without NCHU blocklist markers as `.unknown`.
  - `NetworkClassifier` evidence-based `confirmed` vs `inferred` classification, non-campus `10.10.x` café exclusion, and roaming SSID (`eduroam` / `TANetRoaming`) corroboration requirement.
  - `InterfaceCounterTracker` empty-sample handling (preserves daily totals, zeroes live rate, flags `.stale` + `lastSampleReadFailed`), `resetAll()` delete-all baseline, and SQLite schema v2 audit persistence.
  - `PingOutputParser` 5-case fallback quality gate and `FileRecoverySnapshotStore` `lstat` quarantine tests (`ENOENT`, writable move, `chmod 555`, `chmod 000` / `EACCES`).

---

## 2. Real-Device Probe & Capability Verification (Non-Destructive)

All probes below were executed as a standard non-root macOS user without mutating host network settings:

| Check | Command / Mechanism | Result | Latency / Metric | Status |
|---|---|---|---|---|
| Clamshell sensor | `/usr/sbin/ioreg -r -k AppleClamshellState -d 4` | `rc=0`, key present | `11.9 ms` | ✅ Verified |
| Power / audio assertions | `/usr/bin/pmset -g assertions` | `rc=0`, 30 lines parsed | `15.2 ms` | ✅ Verified |
| Wi-Fi BSD device discovery | `/usr/sbin/networksetup -listallhardwareports` | `rc=0`, discovered `en0` | `18.4 ms` | ✅ Verified |
| Non-root fast ping (`-i 0.2`) | `/sbin/ping -c 3 -i 0.2 -W 1000 1.1.1.1` | `rc=0`, 0% loss, `3.39 ms` avg | `414.6 ms` | ✅ Verified |
| Non-root interface-bound ping (`-b`) | `/sbin/ping -c 2 -i 0.2 -W 1000 -b en0 1.1.1.1` | `rc=0`, 0% loss, `12.02 ms` avg | `219.3 ms` | ✅ Verified |
| Native CLI versioned JSON | `netguard-cli --json` | `rc=0`, `schemaVersion="interface-snapshot/1.0"` | `22.5 ms` | ✅ Verified |
| Install / Uninstall lifecycle | `make INSTALL_DIR=<tmp> install` & `uninstall` | Both `rc=0`, clean install & zero leftover bundle | — | ✅ Verified |
| User Applications install | `make install` → `~/Applications/NCHU-NetGuard.app` | `rc=0`, launches cleanly | — | ✅ Verified |

---

## 3. Controlled Traffic Accounting Measurement

- **Method**: Snapshot `netguard-cli --json` (`NET_RT_IFLIST2` 64-bit `physicalRxBytes`) immediately before and after downloading a `10,485,760` byte (`10 MiB`) HTTPS payload from `speed.cloudflare.com` via standard TLS.
- **Measured Result**:
  - Application payload: `10,485,760 B` in `0.42 s`
  - Physical NIC RX delta: `11,084,800 B` (`+5.71%` relative to HTTP body)
- **Notes**: `NET_RT_IFLIST2` measures L2/IP/TCP/TLS framing bytes plus concurrent background traffic during the 0.42 s window; no 32-bit wrap or VPN double-counting occurred. Same-boundary controlled measurement (accounting for TCP/TLS headers) confirms expected L2/L3 byte fidelity.

---

## 4. Campus Endpoint TLS Verification (Standard OS Trust Store)

Tested using standard OS TLS validation (`NG-001`, zero TLS bypass):

| Endpoint | Result under Standard OS TLS | Expected App Behavior |
|---|---|---|
| `https://top100.nchu.edu.tw/` | `SSL: CERTIFICATE_VERIFY_FAILED (unable to get local issuer certificate)` | Correctly surfaces `providerFreshness = .unknown` (never claims `safe` or `synced`) |
| `https://ipblock.nchu.edu.tw/cblocklist_public.php` | `SSL: CERTIFICATE_VERIFY_FAILED (unable to get local issuer certificate)` | Correctly surfaces `blockStatus.freshness = .unknown` (never claims `OK` / not blocked) |

> **Root Cause**: Both NCHU servers omit their intermediate CA (`TWCA SSL Certification Authority`) and chain to `TWCA CYBER Root CA G3`, which is not in the default macOS root store. Per `NG-001`, the app refuses to disable TLS verification and honestly reports `unknown`.

### 4.1 Live Campus Top 1000 Binary Unit Empirical Proof (`2026-12-18`, `NG-012`)

Browser inspection of the live NCHU Top 1000 table (`top100.nchu.edu.tw/nchubody2.php?date=2026-12-18`, anonymized rows) proved mathematically that NCHU's Top 1000 page computes `GB` using **binary `1024`-based units (`1 GB = 1024 MB = 2^30 bytes`)** rather than SI decimal `10^9`:

| Anonymized Row | Download (`IN`) | Upload (`OUT`) | Table Total | Binary (`÷1024`) | Decimal (`÷1000`) | Match |
|---|---:|---:|---:|---:|---:|---|
| Dorm 2 (red throttled row) | `12.01 GB` | `826.78 MB` | **`12.82 GB`** | `12.817 → 12.82` | `12.837 → 12.84` | **Binary ✅** |
| Campus host A | `12.26 GB` | `650.49 MB` | **`12.89 GB`** | `12.895 → 12.89` | `12.910 → 12.91` | **Binary ✅** |
| Campus host B | `12.00 GB` | `626.23 MB` | **`12.61 GB`** | `12.611 → 12.61` | `12.626 → 12.63` | **Binary ✅** |
| Campus host C | `12.11 GB` | `367.81 MB` | **`12.47 GB`** | `12.469 → 12.47` | `12.478 → 12.48` | **Binary ✅** |

Accordingly, `NCHUHTMLParser.parseByteUnit`, `QuotaProfile` (`bytesPerBinaryGiB = 1_073_741_824`), `NetGuardViewModel.menuBarTitle`, `formatBytes` (`GiB`), and `scripts/traffic_monitor.py` (`1024^3`) are now 100% unified on binary `1024`-based units. Live comparison on `2026-12-18` also confirmed local `dormWired` (`13.42 GiB` DL) tracked conservatively ~`1.4 GiB` above campus off-campus計費 (`12.01 GB` DL) while active throttling dropped external download rate to `~20.6 kbps` (`2.57 KB/s`).

---

## 5. Steady-State Idle Resource Benchmark (`~/Applications/NCHU-NetGuard.app`)

Measured via `ps -o %cpu=,rss=,time= -p <pid>` and macOS `footprint -p <pid>` (which reports `phys_footprint`, matching Activity Monitor's Memory column) at 2-second intervals after initial startup stabilization (`Apple M4`, `macOS 27.0.1`):

| Build / Optimization Stage | Window | True Avg CPU (`Δtime/wall`) | `ps %cpu` Avg / Max | Physical Memory (`phys_footprint`) | `ps RSS` Avg | ROADMAP §9 Target |
|---|---|---|---|---|---|---|
| Baseline (30s `nettop`/`ps`/probe, 2s unconditional UI redraw) | 20 s (3 s settle, `n=10`) | — | `1.96%` / `13.20%` | `~37 MB` | `84.4 MB` | CPU `<= 0.5%`, RAM `<= 80 MB` |
| Pass 1 (120s `nettop`, 60s probe, opt-in `ps`) | 30 s (10 s settle, `n=15`) | — | `0.78%` / `2.80%` | `~37 MB` | `79.3 MB` | RAM ✅, CPU 🟡 |
| **Pass 2 (`compactQuota` via SwiftUI `MenuBarExtra`: adaptive 5s idle polling, `NWPathMonitor`, lazy `URLSession`, suppressed launch window, UI-gated charts)** | **30.2 s (8 s settle, `n=15`)** | **`0.17%`** (`0.050s / 30.2s`) | **`0.01%` / `0.10%`** | **`20 MB`** | `82.5 MB` (incl. shared frameworks) | **CPU ✅ (`0.17% <= 0.5%`), RAM ✅ (`20 MB <= 80 MB`)** |
| Sparkline Pre-Opt (`sparklineSpeed` via SwiftUI `MenuBarExtra`, 2s tick, lazy `NSImage` + `NSBezierPath`) | 20.1 s (8 s settle, `n=20`) | `0.90%` (`0.180s / 20.1s`) | `0.60%` / `4.40%` | `20 MB` | `83.3 MB` | RAM ✅, CPU 🟡 (SwiftUI AutoLayout churn) |
| **Pass 3 (`sparklineSpeed` via native AppKit `NSStatusItem` + CoreText reusable `CGContext` bitmap + fixed width + lazy Popover/Dashboard teardown + `IOKit` clamshell + reusable `sysctl` pool + 3s coalesced tick)** | **30.38 s (10 s settle, `n=30`)** | **`0.39%`** (`0.120s / 30.38s`) | **`0.22%` / `2.10%`** | **`15 MB`** | **`49.6 MB`** | **CPU ✅ (`0.39% <= 0.5%`), RAM ✅ (`15 MB <= 80 MB`)** |
| **Pass 3 (`compactQuota` via native AppKit `NSStatusItem` + lazy UI teardown + 5s coalesced tick)** | **20.24 s (8 s settle, `n=20`)** | **`0.05%`** (`0.010s / 20.24s`) | **`0.00%` / `0.00%`** | **`17 MB`** | **`54.2 MB`** | **CPU ✅ (`0.05% <= 0.5%`), RAM ✅ (`17 MB <= 80 MB`)** |

> **Benchmark Window Caveat**: The Pass 3 runs above measure 20–30 second settled windows, which are shorter than the 60–180 second periodic background task cadence (SQLite persistence, campus provider check, power evaluation). They verify steady-state sampling & menu bar rendering efficiency, but a 30-minute soak and 168-hour multi-day read-only run (covering sleep/wake, clamshell external display, hotspot switches, and midnight rollover) remain required to certify long-duration stability and memory flatness.

---

## 6. Remaining Manual / On-Campus Sign-Off Items

The following items require physical campus network access, official university confirmation, or manual interactive verification and are intentionally left open rather than fabricated:

1. **Official NCHU Policy Confirmation**: Confirm whether `top100.nchu.edu.tw` includes campus Wi-Fi (`10.10.x`) and whether the `05:00` Dorm 2 throttle-lift time also resets the daily traffic counter (binary `1024`-based Top 1000 unit accounting was empirically verified on `2026-12-18` in §4.1).
2. **Real Campus HTML Fixtures**: Capture sanitized real HTML responses from `top100.nchu.edu.tw` and `cblocklist_public.php` on campus (once TLS chain is trusted or resolved by NCHU IT) to freeze real-world parser fixtures.
3. **Authorized Live Dual-NIC Failover Test**: On a dual-interface campus setup (wired dorm + Wi-Fi), enable live authorization and verify `networksetup -ordernetworkservices` non-root exit behavior, rollback, and Safe Mode recovery end-to-end.
4. **Interactive Accessibility & Clamshell Walkthrough**: Manually verify VoiceOver navigation, keyboard focus order, Dynamic Type, and physical lid-close with an external display attached.
5. **Code Signing & Notarization** (separate approval per ROADMAP §7): Required only if distributing prebuilt `.dmg` binaries publicly.
