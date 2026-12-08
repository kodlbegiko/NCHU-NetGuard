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

/// Distinguishes "parsed N valid rows and IP was not listed" from "0 rows parsed / broken HTML" (P0-5).
public struct NCHUTop100ParseResult: Sendable, Equatable {
    public let parsedRowCount: Int
    public let matchedEntry: NCHUTop100Entry?
}

public struct NCHUBlockStatus: Codable, Sendable, Equatable {
    public let isBlocked: Bool
    public let reason: String?
    public let observedAt: Date
    public let freshness: DataFreshness
}

/// Pure, deterministic HTML parsers for NCHU campus endpoints (ROADMAP R4.5).
public enum NCHUHTMLParser {
    /// Unified SI decimal units (10^9 / 10^6 / 10^3) matching `QuotaProfile.bytesPerDecimalGB` (P0-4)
    /// with overflow clamping to prevent `UInt64(Double)` trap crashes (P1-13).
    public static func parseByteUnit(_ raw: String) -> UInt64? {
        let stripped = raw
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        let multiplier: Double
        let numberPart: String
        if stripped.hasSuffix("GB") {
            multiplier = 1_000_000_000.0
            numberPart = stripped.replacingOccurrences(of: "GB", with: "").trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("MB") {
            multiplier = 1_000_000.0
            numberPart = stripped.replacingOccurrences(of: "MB", with: "").trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("KB") {
            multiplier = 1_000.0
            numberPart = stripped.replacingOccurrences(of: "KB", with: "").trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

        guard let value = Double(numberPart), value.isFinite, value >= 0 else { return nil }
        let scaled = value * multiplier
        guard scaled.isFinite else { return UInt64.max }
        if scaled >= Double(UInt64.max) { return UInt64.max }
        return UInt64(scaled.rounded(.down))
    }

    /// Parses Top 1000 HTML table with exact IP matching and row count tracking (P0-5).
    public static func parseTop1000WithStatus(html: String, targetIP: String) -> NCHUTop100ParseResult {
        let pattern = #"<td[^>]*>(\d+)</td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>.*?<td[^>]*><nobr>(.*?)</nobr></td>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            return NCHUTop100ParseResult(parsedRowCount: 0, matchedEntry: nil)
        }

        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var validRows = 0
        var matched: NCHUTop100Entry?

        for m in matches where m.numberOfRanges == 7 {
            let rankStr = nsHTML.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let unitRaw = nsHTML.substring(with: m.range(at: 2))
            let ipRaw = nsHTML.substring(with: m.range(at: 3))
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let dlRaw = nsHTML.substring(with: m.range(at: 4))
            let ulRaw = nsHTML.substring(with: m.range(at: 5))
            let totalRaw = nsHTML.substring(with: m.range(at: 6))

            if let rank = Int(rankStr),
               let dl = parseByteUnit(dlRaw),
               let ul = parseByteUnit(ulRaw),
               let total = parseByteUnit(totalRaw) {
                validRows += 1
                if ipRaw == targetIP {
                    let unit = unitRaw
                        .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    matched = NCHUTop100Entry(rank: rank, unit: unit, ipAddress: ipRaw, rxBytes: dl, txBytes: ul, totalBytes: total)
                }
            }
        }
        return NCHUTop100ParseResult(parsedRowCount: validRows, matchedEntry: matched)
    }

    public static func parseTop1000(html: String, targetIP: String) -> NCHUTop100Entry? {
        parseTop1000WithStatus(html: html, targetIP: targetIP).matchedEntry
    }

    /// Parses NCHU blocklist HTML. When `targetIP` is provided and the page contains IP entries,
    /// requires an exact IP match so another host's block does not falsely flag this Mac (P0-3).
    public static func parseBlocklist(html: String, targetIP: String? = nil, observedAt: Date) -> NCHUBlockStatus {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .unknown)
        }

        let ipRegex = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
        let nsHTML = html as NSString
        let pageContainsIPs = (ipRegex?.firstMatch(in: html, range: NSRange(location: 0, length: nsHTML.length)) != nil)

        if let targetIP, !targetIP.isEmpty, pageContainsIPs {
            let escapedIP = NSRegularExpression.escapedPattern(for: targetIP)
            let exactPattern = "(?<![0-9.])\(escapedIP)(?![0-9.])"
            let matchesSelf = html.range(of: exactPattern, options: .regularExpression) != nil
            guard matchesSelf else {
                return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .fresh)
            }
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
    private let session: URLSession
    private var lastFetchAt: Date?
    private var lastBlocklistFetchAt: Date?
    private var cachedObservation: ProviderUsageObservation?
    private var cachedBlockStatus: NCHUBlockStatus?

    public init(minIntervalSeconds: TimeInterval = 60.0, cacheTTLSeconds: TimeInterval = 300.0) {
        self.minIntervalSeconds = minIntervalSeconds
        self.cacheTTLSeconds = cacheTTLSeconds
        self.session = URLSession(configuration: .ephemeral)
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
    /// Rate-limited; returns `.unknown` on TLS/network/HTTP/parse failure (P0-5).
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
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
                recordObservation(unknown, fetchedAt: now)
                return (nil, unknown)
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: big5Encoding) ?? String(data: data, encoding: .utf8) ?? ""
            let parsed = NCHUHTMLParser.parseTop1000WithStatus(html: html, targetIP: targetIP)

            // P0-5: 0 parsed rows means layout changed or malformed HTML -> MUST be `.unknown`, never `.fresh`!
            guard parsed.parsedRowCount > 0 else {
                let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
                recordObservation(unknown, fetchedAt: now)
                return (nil, unknown)
            }

            if let entry = parsed.matchedEntry {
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

    /// Rate-limited NCHU IP blocklist check using standard OS TLS validation (NG-001, P0-3).
    public func fetchBlocklist(targetIP: String? = nil, now: Date = Date()) async -> NCHUBlockStatus {
        if let last = lastBlocklistFetchAt, now.timeIntervalSince(last) < minIntervalSeconds, let cached = cachedBlockStatus {
            return cached
        }
        guard let url = URL(string: "https://ipblock.nchu.edu.tw/cblocklist_public.php") else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
        request.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            lastBlocklistFetchAt = now
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let st = NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
                cachedBlockStatus = st
                return st
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: big5Encoding) ?? ""
            let st = NCHUHTMLParser.parseBlocklist(html: html, targetIP: targetIP, observedAt: now)
            cachedBlockStatus = st
            return st
        } catch {
            lastBlocklistFetchAt = now
            let st = NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
            cachedBlockStatus = st
            return st
        }
    }
}
