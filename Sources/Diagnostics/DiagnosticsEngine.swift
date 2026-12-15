import Foundation
import NetGuardCore
import RecoveryEngine
import TrafficEngine

public enum DiagnosticSeverity: String, Codable, Sendable, Equatable {
    case ok
    case warning
    case error
}

public struct DiagnosticIssue: Codable, Sendable, Equatable {
    public let code: String
    public let severity: DiagnosticSeverity
    public let summary: String
    public let remediation: String
}

public struct RedactedDiagnosticsReport: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let generatedAt: Date
    public let safeModeActive: Bool
    public let issues: [DiagnosticIssue]
}

/// Evaluates network/DNS/VPN/recovery health and exports redacted diagnostics reports (ROADMAP R4.5).
public enum DiagnosticsEngine {
    public static func evaluate(
        network: NetworkSnapshot,
        safeModeActive: Bool,
        providerFreshness: DataFreshness,
        at now: Date = Date()
    ) -> RedactedDiagnosticsReport {
        var issues: [DiagnosticIssue] = []

        if safeModeActive {
            issues.append(DiagnosticIssue(
                code: "DIAG-SAFE-MODE",
                severity: .error,
                summary: "Safe Mode is active due to a prior recovery or mutation failure.",
                remediation: "Review pending recovery snapshot and restore network settings before re-enabling automation."
            ))
        }

        if network.primaryInterface == nil || network.reachability == .offline {
            issues.append(DiagnosticIssue(
                code: "DIAG-OFFLINE",
                severity: .error,
                summary: "No active reachable primary network interface detected.",
                remediation: "Check Ethernet cable or Wi-Fi connection in macOS System Settings."
            ))
        }

        if network.dnsServers.isEmpty {
            issues.append(DiagnosticIssue(
                code: "DIAG-NO-DNS",
                severity: .warning,
                summary: "No DNS servers reported for current network snapshot.",
                remediation: "Renew DHCP lease or verify DNS settings."
            ))
        }

        if network.hasActiveVPN {
            issues.append(DiagnosticIssue(
                code: "DIAG-VPN-ACTIVE",
                severity: .warning,
                summary: "Active VPN tunnel detected; tunnel counters are deduplicated from physical totals.",
                remediation: "No action required unless split-routing conflicts with VPN policy."
            ))
        }

        if providerFreshness == .unknown || providerFreshness == .stale {
            issues.append(DiagnosticIssue(
                code: "DIAG-PROVIDER-FRESHNESS",
                severity: .warning,
                summary: "Campus provider status is \(providerFreshness.rawValue); do not assume safe.",
                remediation: "Verify campus connectivity and TLS certificate trust."
            ))
        }

        if issues.isEmpty {
            issues.append(DiagnosticIssue(
                code: "DIAG-OK",
                severity: .ok,
                summary: "All diagnostic checks passed.",
                remediation: "None."
            ))
        }

        return RedactedDiagnosticsReport(
            schemaVersion: NetGuardSchema.currentVersion,
            generatedAt: now,
            safeModeActive: safeModeActive,
            issues: issues
        )
    }

    /// Scrubs personal home directory paths (`/Users/<name>/`), IPv4, and IPv6 addresses before sharing logs.
    public static func redactSensitiveText(_ input: String) -> String {
        var text = input.replacingOccurrences(
            of: #"/Users/[^/\s"'\\]+"#,
            with: "/Users/<REDACTED>",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            with: "<REDACTED_IP>",
            options: .regularExpression
        )
        // Redact IPv6 addresses (compressed `::` or >= 4 hex groups) without touching HH:MM:SS ISO8601 timestamps
        text = text.replacingOccurrences(
            of: #"(?<![0-9A-Fa-f:])(?:(?:[0-9A-Fa-f]{1,4}:){3,7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?|::(?:[0-9A-Fa-f]{1,4}:){0,5}[0-9A-Fa-f]{1,4})(?![0-9A-Fa-f:])"#,
            with: "<REDACTED_IPV6>",
            options: .regularExpression
        )
        return text
    }
}
