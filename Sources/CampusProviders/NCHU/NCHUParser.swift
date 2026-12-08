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

    /// Fetches NCHU Top 1000 using standard OS TLS validation (NG-001).
    /// Rate-limited and never treats TLS/network/HTTP failures as "safe".
    public func fetchTop1000(targetIP: String, now: Date = Date()) async -> (entry: NCHUTop100Entry?, observation: ProviderUsageObservation) {
        guard targetIP.hasPrefix("140.120.") else {
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown))
        }
        if !canFetch(at: now) {
            if let cached = cachedObservation {
                return (nil, ProviderUsageObservation(rxBytes: cached.rxBytes, txBytes: cached.txBytes, observedAt: cached.observedAt, freshness: freshness(at: now)))
            }
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown))
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: now)
        guard let url = URL(string: "https://top100.nchu.edu.tw/nchubody2.php?date=\(dateStr)") else {
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown))
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
        request.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
                recordObservation(unknown, fetchedAt: now)
                return (nil, unknown)
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: big5Encoding) ?? String(data: data, encoding: .utf8) ?? ""
            if let entry = NCHUHTMLParser.parseTop1000(html: html, targetIP: targetIP) {
                let obs = ProviderUsageObservation(rxBytes: entry.rxBytes, txBytes: entry.txBytes, observedAt: now, freshness: .fresh)
                recordObservation(obs, fetchedAt: now)
                return (entry, obs)
            } else {
                let obs = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: now, freshness: .fresh)
                recordObservation(obs, fetchedAt: now)
                return (nil, obs)
            }
        } catch {
            let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
            recordObservation(unknown, fetchedAt: now)
            return (nil, unknown)
        }
    }

    /// Fetches NCHU IP blocklist status using standard OS TLS validation (NG-001).
    public func fetchBlocklist(now: Date = Date()) async -> NCHUBlockStatus {
        guard let url = URL(string: "https://ipblock.nchu.edu.tw/cblocklist_public.php") else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
        request.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: big5Encoding) ?? ""
            return NCHUHTMLParser.parseBlocklist(html: html, observedAt: now)
        } catch {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
        }
    }
}
