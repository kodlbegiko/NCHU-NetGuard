import Foundation
import NetGuardCore
import TrafficEngine

public struct NCHUTop100Entry: Codable, Sendable, Equatable {
    public let rank: Int
    public let unit: String
    public let ipAddress: String
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let totalBytes: UInt64
}

public struct NCHUBlockStatus: Codable, Sendable, Equatable {
    public let isBlocked: Bool
    public let reason: String?
    public let observedAt: Date
    public let freshness: DataFreshness
}

/// Pure, deterministic HTML parsers for NCHU campus endpoints (ROADMAP R4.5).
public enum NCHUHTMLParser {
    public static func parseByteUnit(_ raw: String) -> UInt64? {
        let stripped = raw
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        let multiplier: Double
        let numberPart: String
        if stripped.hasSuffix("GB") {
            multiplier = 1_073_741_824.0
            numberPart = stripped.replacingOccurrences(of: "GB", with: "").trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("MB") {
            multiplier = 1_048_576.0
            numberPart = stripped.replacingOccurrences(of: "MB", with: "").trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("KB") {
            multiplier = 1024.0
            numberPart = stripped.replacingOccurrences(of: "KB", with: "").trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

        guard let value = Double(numberPart), value.isFinite, value >= 0 else { return nil }
        return UInt64((value * multiplier).rounded(.down))
    }

    /// Parses a Top 1000 HTML table and looks for an exact IP match (never substring-matching `140.120.1.1` against `140.120.1.10`).
    public static func parseTop1000(html: String, targetIP: String) -> NCHUTop100Entry? {
        let pattern = #"<td[^>]*>(\d+)</td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            return nil
        }

        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        for m in matches where m.numberOfRanges == 7 {
            let rankStr = nsHTML.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let unitRaw = nsHTML.substring(with: m.range(at: 2))
            let ipRaw = nsHTML.substring(with: m.range(at: 3))
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let dlRaw = nsHTML.substring(with: m.range(at: 4))
            let ulRaw = nsHTML.substring(with: m.range(at: 5))
            let totalRaw = nsHTML.substring(with: m.range(at: 6))

            if ipRaw == targetIP,
               let rank = Int(rankStr),
               let dl = parseByteUnit(dlRaw),
               let ul = parseByteUnit(ulRaw),
               let total = parseByteUnit(totalRaw) {
                let unit = unitRaw
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return NCHUTop100Entry(rank: rank, unit: unit, ipAddress: ipRaw, rxBytes: dl, txBytes: ul, totalBytes: total)
            }
        }
        return nil
    }

    public static func parseBlocklist(html: String, observedAt: Date) -> NCHUBlockStatus {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .unknown)
        }
        if let start = html.range(of: "<font color=red>", options: .caseInsensitive),
           let end = html[start.upperBound...].range(of: "</font>", options: .caseInsensitive) {
            let content = String(html[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                return NCHUBlockStatus(isBlocked: true, reason: content, observedAt: observedAt, freshness: .fresh)
            }
        }
        return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .fresh)
    }
}

/// Rate-limited, TTL-aware campus provider wrapper using standard OS TLS validation.
public actor NCHUCampusProvider {
    private let minIntervalSeconds: TimeInterval
    private let cacheTTLSeconds: TimeInterval
    private var lastFetchAt: Date?
    private var cachedObservation: ProviderUsageObservation?

    public init(minIntervalSeconds: TimeInterval = 60.0, cacheTTLSeconds: TimeInterval = 300.0) {
        self.minIntervalSeconds = minIntervalSeconds
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    public func freshness(at now: Date) -> DataFreshness {
        guard let cached = cachedObservation, let observedAt = cached.observedAt else {
            return .unknown
        }
        return now.timeIntervalSince(observedAt) <= cacheTTLSeconds ? cached.freshness : .stale
    }

    public func canFetch(at now: Date) -> Bool {
        guard let lastFetchAt else { return true }
        return now.timeIntervalSince(lastFetchAt) >= minIntervalSeconds
    }

    public func recordObservation(_ observation: ProviderUsageObservation, fetchedAt now: Date) {
        lastFetchAt = now
        cachedObservation = observation
    }
}
