import Foundation
import NetGuardCore

public enum ClassificationConfidence: String, Codable, Sendable, Equatable {
    case confirmed
    case inferred
    case unknown
}

public struct InterfaceIdentityInput: Sendable, Equatable {
    public let interfaceName: String
    public let isWifiInterface: Bool
    public let ipv4: String?
    public let gateway: String?
    public let dnsServers: [String]
    public let dnsSearchDomains: [String]
    public let wifiSSID: String?

    public init(
        interfaceName: String,
        isWifiInterface: Bool,
        ipv4: String?,
        gateway: String? = nil,
        dnsServers: [String] = [],
        dnsSearchDomains: [String] = [],
        wifiSSID: String? = nil
    ) {
        self.interfaceName = interfaceName
        self.isWifiInterface = isWifiInterface
        self.ipv4 = ipv4
        self.gateway = gateway
        self.dnsServers = dnsServers
        self.dnsSearchDomains = dnsSearchDomains
        self.wifiSSID = wifiSSID
    }
}

public struct NetworkClassificationResult: Sendable, Equatable {
    public let scope: QuotaScope
    public let confidence: ClassificationConfidence
    public let reason: String

    public init(scope: QuotaScope, confidence: ClassificationConfidence, reason: String) {
        self.scope = scope
        self.confidence = confidence
        self.reason = reason
    }
}

/// Deterministic, evidence-based network scope classifier distinguishing `confirmed` vs `inferred` (R5).
/// Also supports independent per-NIC classification for simultaneous wired + Wi-Fi setups.
/// Cross-university roaming SSIDs (`eduroam`, `TANetRoaming`) are NEVER marked `confirmed` NCHU
/// without corroborating NCHU DNS/gateway/subnet evidence.
public enum NetworkClassifier {
    private static let nchuExclusiveSSIDKeywords = ["nchu"]
    private static let roamingSSIDKeywords = ["eduroam", "tanetroaming"]

    public static func classify(_ input: InterfaceIdentityInput) -> NetworkClassificationResult {
        guard let ip = input.ipv4?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty, ip != "—" else {
            return NetworkClassificationResult(scope: .unclassified, confidence: .unknown, reason: "No IPv4 address on \(input.interfaceName)")
        }

        let hasNCHUGateway = input.gateway?.hasPrefix("140.120.") == true
        let hasNCHUDNS = input.dnsServers.contains(where: { $0.hasPrefix("140.120.") })
        let hasNCHUDomain = input.dnsSearchDomains.contains(where: { $0.lowercased().contains("nchu.edu.tw") })
        let hasCampusNetworkEvidence = hasNCHUGateway || hasNCHUDNS || hasNCHUDomain

        let normalizedSSID = input.wifiSSID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasNCHUExclusiveSSID: Bool = {
            guard let ssid = normalizedSSID, !ssid.isEmpty, ssid != "<redacted>" else { return false }
            return nchuExclusiveSSIDKeywords.contains(where: { ssid.contains($0) })
        }()
        let hasRoamingSSID: Bool = {
            guard let ssid = normalizedSSID, !ssid.isEmpty, ssid != "<redacted>" else { return false }
            return roamingSSIDKeywords.contains(where: { ssid.contains($0) })
        }()
        let hasExplicitNonNCHUSSID: Bool = {
            guard let ssid = normalizedSSID, !ssid.isEmpty, ssid != "<redacted>" else { return false }
            return !hasNCHUExclusiveSSID && !hasRoamingSSID
        }()

        // 1. NCHU wired campus subnet (140.120.x.x on non-Wi-Fi interface)
        if ip.hasPrefix("140.120.") && !input.isWifiInterface {
            if hasCampusNetworkEvidence {
                return NetworkClassificationResult(
                    scope: .dormWired,
                    confidence: .confirmed,
                    reason: "140.120.x.x wired link corroborated by campus DNS/gateway"
                )
            }
            return NetworkClassificationResult(
                scope: .dormWired,
                confidence: .inferred,
                reason: "140.120.x.x wired prefix (DNS/gateway unverified)"
            )
        }

        // 2. Wi-Fi interface classification
        if input.isWifiInterface {
            if hasNCHUExclusiveSSID && (ip.hasPrefix("10.") || ip.hasPrefix("140.120.")) {
                return NetworkClassificationResult(
                    scope: .campusWifi,
                    confidence: .confirmed,
                    reason: "NCHU-exclusive Wi-Fi SSID matched with campus IP range"
                )
            }
            if hasRoamingSSID {
                // Cross-university roaming (eduroam / TANetRoaming): require NCHU DNS/gateway or 140.120.x.x
                // before crediting traffic to NCHU campus Wi-Fi quota.
                if ip.hasPrefix("140.120.") || hasCampusNetworkEvidence {
                    return NetworkClassificationResult(
                        scope: .campusWifi,
                        confidence: .confirmed,
                        reason: "Roaming Wi-Fi SSID corroborated by NCHU DNS/gateway/subnet"
                    )
                }
                return NetworkClassificationResult(
                    scope: .unclassified,
                    confidence: .unknown,
                    reason: "Roaming Wi-Fi SSID (eduroam/TANetRoaming) without NCHU network evidence; confirm manually"
                )
            }
            if ip.hasPrefix("140.120.") {
                return NetworkClassificationResult(
                    scope: .campusWifi,
                    confidence: hasCampusNetworkEvidence ? .confirmed : .inferred,
                    reason: hasCampusNetworkEvidence
                        ? "140.120.x.x Wi-Fi corroborated by campus DNS/gateway"
                        : "140.120.x.x Wi-Fi prefix"
                )
            }
            if ip.hasPrefix("10.10.") {
                if hasExplicitNonNCHUSSID {
                    return NetworkClassificationResult(
                        scope: .externalUnmetered,
                        confidence: .confirmed,
                        reason: "10.10.x.x Wi-Fi on non-campus SSID"
                    )
                }
                if hasCampusNetworkEvidence {
                    return NetworkClassificationResult(
                        scope: .campusWifi,
                        confidence: .confirmed,
                        reason: "10.10.x.x Wi-Fi corroborated by campus DNS/gateway"
                    )
                }
                // If DNS servers are explicitly non-campus (e.g., private café 192.168/10.x without nchu.edu.tw), avoid false-positive campus quota
                if !input.dnsServers.isEmpty && !hasNCHUDNS && !hasNCHUDomain && !hasNCHUGateway {
                    return NetworkClassificationResult(
                        scope: .externalUnmetered,
                        confidence: .inferred,
                        reason: "10.10.x.x Wi-Fi without NCHU DNS/domain/SSID evidence"
                    )
                }
                return NetworkClassificationResult(
                    scope: .campusWifi,
                    confidence: .inferred,
                    reason: "10.10.x.x Wi-Fi prefix (SSID/DNS unavailable)"
                )
            }
        }

        return NetworkClassificationResult(
            scope: .externalUnmetered,
            confidence: hasExplicitNonNCHUSSID ? .confirmed : .inferred,
            reason: "External / hotspot IPv4 (\(input.interfaceName))"
        )
    }
}

public struct PingMetrics: Sendable, Equatable {
    public let averageLatencyMs: Double?
    public let jitterMs: Double?
    public let packetLossPercent: Double?

    public init(averageLatencyMs: Double?, jitterMs: Double?, packetLossPercent: Double?) {
        self.averageLatencyMs = averageLatencyMs
        self.jitterMs = jitterMs
        self.packetLossPercent = packetLossPercent
    }
}

/// Deterministic macOS `/sbin/ping` output parser and failover quality gate.
public enum PingOutputParser {
    public static func parse(_ output: String) -> PingMetrics {
        var avgMs: Double?
        var jitterMs: Double?
        var lossPct: Double?
        for line in output.components(separatedBy: .newlines) {
            if line.contains("packet loss") {
                if let range = line.range(of: #"(\d+(?:\.\d+)?)% packet loss"#, options: .regularExpression) {
                    let matched = String(line[range]).replacingOccurrences(of: "% packet loss", with: "")
                    lossPct = Double(matched)
                }
            } else if line.contains("round-trip") || line.contains("rtt") {
                let parts = line.components(separatedBy: "=")
                if parts.count >= 2 {
                    let metrics = parts[1]
                        .trimmingCharacters(in: .whitespaces)
                        .components(separatedBy: " ").first?
                        .components(separatedBy: "/") ?? []
                    if metrics.count >= 2 {
                        avgMs = Double(metrics[1])
                    }
                    if metrics.count >= 4 {
                        jitterMs = Double(metrics[3])
                    }
                }
            }
        }
        return PingMetrics(averageLatencyMs: avgMs, jitterMs: jitterMs, packetLossPercent: lossPct)
    }

    public static func evaluateFallbackHealth(
        interfaceName: String,
        exitCode: Int32,
        metrics: PingMetrics,
        evaluator: LinkQualityEvaluator = LinkQualityEvaluator(),
        sampledAt: Date = Date()
    ) -> (healthy: Bool, score: LinkQualityScore) {
        let sample = LinkProbeSample(
            interfaceName: interfaceName,
            reachable: exitCode == 0 && metrics.averageLatencyMs != nil,
            latencyMs: metrics.averageLatencyMs,
            packetLossRatio: (metrics.packetLossPercent ?? 100.0) / 100.0,
            probeBytesUsed: 192,
            sampledAt: sampledAt
        )
        let quality = evaluator.score(sample)
        let healthy = sample.reachable
            && quality.reachability == .reachable
            && quality.score >= 50
            && (metrics.packetLossPercent ?? 100.0) <= 25.0
            && (metrics.averageLatencyMs ?? 9999.0) <= 250.0
        return (healthy, quality)
    }
}
