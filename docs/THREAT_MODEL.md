# Threat Model (R4.0 Foundation)

## Assets
- Host macOS network configuration (service order, additional static routes, Wi-Fi power state).
- Running user applications and unsaved work (developer tools, browsers, sync clients).
- Local traffic state and history (`~/Library/Application Support/NCHUNetGuard/netguard.sqlite`, `~/.nchu_network_snapshot.json`; legacy archival paths: `~/.nchu_traffic_state.json`, `~/.nchu_network_snapshot_legacy.json`).
- Accuracy of campus quota and blocklist status.

## Threats & Mitigations

| Threat | Impact | R4.0 Mitigation |
|---|---|---|
| MITM / invalid TLS cert on campus endpoints (`NG-001`) | Spoofed "safe" blocklist or traffic data | Standard OS TLS trust evaluation in Swift (`URLSession`) and Python (`ssl.create_default_context()`); errors report `unknown`. |
| Unchecked `networksetup` mutations (`NG-003`, `NG-004`) | Broken routing, lost connectivity, overwritten user settings | All mutations default off, check exit status via `runSystemCommand`, and capture `~/.nchu_network_snapshot.json` before changes. |
| Forced process termination / orphaned `SIGSTOP` (`NG-005`) | Data loss or permanently frozen apps | Removed `SIGKILL`/`pkill`; graceful `NSRunningApplication.terminate()` only; `quitApp()` sends `SIGCONT` to any `pausedPIDs`. |
| AppleScript string injection | Arbitrary script execution via notification content | Escape `\` and `"` before constructing `osascript` notification strings. |
| Hardcoded user paths & IPs (`NG-006`) | Privacy leak in public repo; broken portability | Removed all `/Users/...` paths and fixed IP/gateway literals; enforced by static CI tests. |
| Partial writes / crash corruption | Lost or unparseable traffic state | Atomic file writes (`.atomic`) for state, history, and network snapshots. |

## Non-Goals
- Bypassing campus network quotas or security controls.
- Scanning or monitoring other hosts on the dormitory subnet.
- Running an always-on root daemon by default.
