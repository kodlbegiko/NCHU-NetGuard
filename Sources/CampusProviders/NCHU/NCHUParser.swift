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

    public init(isBlocked: Bool, reason: String?, observedAt: Date, freshness: DataFreshness) {
        self.isBlocked = isBlocked
        self.reason = reason
        self.observedAt = observedAt
        self.freshness = freshness
    }
}

/// Pure, deterministic HTML parsers for NCHU campus endpoints (ROADMAP R4.5).
public enum NCHUHTMLParser {
    /// Binary 1024-based units (`2^30 / 2^20 / 2^10`) matching `QuotaProfile.bytesPerBinaryGiB`
    /// and empirically verified live NCHU Top 1000 arithmetic (e.g. `12.01 GB + 826.78 MB = 12.82 GB`, NG-012),
    /// with overflow clamping to prevent `UInt64(Double)` trap crashes (P1-13).
    public static func parseByteUnit(_ raw: String) -> UInt64? {
        let stripped = raw
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        let multiplier: Double
        let numberPart: String
        if stripped.hasSuffix("GB") || stripped.hasSuffix("GIB") {
            multiplier = 1_073_741_824.0
            numberPart = stripped
                .replacingOccurrences(of: "GIB", with: "")
                .replacingOccurrences(of: "GB", with: "")
                .trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("MB") || stripped.hasSuffix("MIB") {
            multiplier = 1_048_576.0
            numberPart = stripped
                .replacingOccurrences(of: "MIB", with: "")
                .replacingOccurrences(of: "MB", with: "")
                .trimmingCharacters(in: .whitespaces)
        } else if stripped.hasSuffix("KB") || stripped.hasSuffix("KIB") {
            multiplier = 1_024.0
            numberPart = stripped
                .replacingOccurrences(of: "KIB", with: "")
                .replacingOccurrences(of: "KB", with: "")
                .trimmingCharacters(in: .whitespaces)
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

    /// Validates that HTML looks like an NCHU blocklist response rather than an arbitrary error/portal page (fail-closed).
    private static func isRecognizedBlocklistPage(_ html: String) -> Bool {
        let lower = html.lowercased()
        let markers = [
            "鎖卡", "封鎖", "超流", "違規", "黑名單", "計資", "中興",
            "cblocklist", "ipblock", "blocklist", "nchu"
        ]
        if markers.contains(where: { lower.contains($0) }) {
            return true
        }
        // Fallback: recognize campus IPv4 subnet entries (140.120.x.x) in a blocklist response
        if html.range(of: #"(?<![0-9.])140\.120\.(?:25[0-5]|2[0-4]\d|1?\d?\d)\.(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![0-9.])"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// Parses NCHU blocklist HTML with row-level IP correlation (R2) and fail-closed page verification.
    /// Requires non-empty `targetIP` and recognized NCHU blocklist markers/schema; arbitrary HTML (e.g.
    /// 502 error page or captive portal) returns `.unknown` instead of green "not blocked".
    public static func parseBlocklist(html: String, targetIP: String?, observedAt: Date) -> NCHUBlockStatus {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let targetIP, !targetIP.isEmpty,
              isRecognizedBlocklistPage(html) else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .unknown)
        }

        let escapedIP = NSRegularExpression.escapedPattern(for: targetIP)
        let exactIPPattern = "(?<![0-9.])\(escapedIP)(?![0-9.])"

        func extractRedText(in segment: String) -> String? {
            // M1: Support color=red / color="red" / color="#ff0000" / color="#f00" AND inline CSS style="color:red|#ff0000"
            let patterns = [
                #"<font\b[^>]*\bcolor\s*=\s*["']?(?:red|#(?:ff0000|f00))["']?[^>]*>(.*?)</font>"#,
                #"<(?:font|span|td|b|strong|p)\b[^>]*\bstyle\s*=\s*["'][^"']*color\s*:\s*(?:red|#(?:ff0000|f00))\b[^"']*["'][^>]*>(.*?)</(?:font|span|td|b|strong|p)>"#
            ]
            let ns = segment as NSString
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
                    continue
                }
                if let match = regex.firstMatch(in: segment, range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges >= 2 {
                    let content = ns.substring(with: match.range(at: 1))
                        .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !content.isEmpty { return content }
                }
            }
            return nil
        }

        // 1. If HTML contains <tr> rows, require exact IP + red text inside the SAME <tr> row.
        if let trRegex = try? NSRegularExpression(pattern: #"<tr\b[^>]*>.*?</tr>"#, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
            let nsHTML = html as NSString
            let rows = trRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
            if !rows.isEmpty {
                for match in rows {
                    let rowHTML = nsHTML.substring(with: match.range)
                    if rowHTML.range(of: exactIPPattern, options: .regularExpression) != nil,
                       let reason = extractRedText(in: rowHTML) {
                        return NCHUBlockStatus(isBlocked: true, reason: reason, observedAt: observedAt, freshness: .fresh)
                    }
                }
                return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .fresh)
            }
        }

        // 2. Single-line / omitted-</tr> fallback: slice between adjacent IPv4 occurrences (up to 4096 chars forward
        // and bounded backward window up to previous IPv4) so single-line layouts neither misattribute another IP's block
        // nor truncate long HTML before the red reason (R1 & M1).
        if let ipRegex = try? NSRegularExpression(pattern: #"(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?![0-9.])"#) {
            let nsHTML = html as NSString
            let ipMatches = ipRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
            if !ipMatches.isEmpty {
                for (idx, match) in ipMatches.enumerated() {
                    let ipFound = nsHTML.substring(with: match.range)
                    guard ipFound == targetIP else { continue }
                    let startLoc = match.range.location
                    let nextIPLoc = (idx + 1 < ipMatches.count) ? ipMatches[idx + 1].range.location : nsHTML.length
                    let forwardCap = (idx + 1 < ipMatches.count) ? 4096 : (nsHTML.length - startLoc)
                    let forwardLen = min(nextIPLoc - startLoc, forwardCap)
                    if forwardLen > 0 {
                        let forwardSeg = nsHTML.substring(with: NSRange(location: startLoc, length: forwardLen))
                        if let reason = extractRedText(in: forwardSeg) {
                            return NCHUBlockStatus(isBlocked: true, reason: reason, observedAt: observedAt, freshness: .fresh)
                        }
                    }
                    // A3: Only check preceding segment when targetIP is the FIRST IPv4 on the page (idx == 0).
                    // When idx > 0, red text between ip[idx-1] and ip[idx] belongs to ip[idx-1] in IP-first layouts,
                    // so checking backward would falsely attribute another host's block reason to targetIP.
                    if idx == 0 {
                        let backwardLen = min(startLoc, 512)
                        if backwardLen > 0 {
                            let backwardStart = startLoc - backwardLen
                            let backwardSeg = nsHTML.substring(with: NSRange(location: backwardStart, length: backwardLen))
                            if let reason = extractRedText(in: backwardSeg) {
                                return NCHUBlockStatus(isBlocked: true, reason: reason, observedAt: observedAt, freshness: .fresh)
                            }
                        }
                    }
                }
                return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .fresh)
            }
        }

        // 3. Personalized page without any IP literals: check red text directly.
        if let reason = extractRedText(in: html) {
            return NCHUBlockStatus(isBlocked: true, reason: reason, observedAt: observedAt, freshness: .fresh)
        }
        return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .fresh)
    }
}

/// Rate-limited, TTL-aware campus provider wrapper using standard OS TLS validation.
public actor NCHUCampusProvider {
    private let minIntervalSeconds: TimeInterval
    private let cacheTTLSeconds: TimeInterval
    private var _session: URLSession?
    private var lastFetchAt: Date?
    private var lastBlocklistFetchAt: Date?
    private var cachedObservation: ProviderUsageObservation?
    private var cachedTargetIP: String?
    private var cachedDateKey: String?
    private var cachedBlockStatus: NCHUBlockStatus?
    private var cachedBlocklistIP: String?

    public init(minIntervalSeconds: TimeInterval = 60.0, cacheTTLSeconds: TimeInterval = 300.0) {
        self.minIntervalSeconds = minIntervalSeconds
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    private func getSession() -> URLSession {
        if let s = _session { return s }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        let s = URLSession(configuration: cfg)
        _session = s
        return s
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

    public func recordObservation(
        _ observation: ProviderUsageObservation,
        targetIP: String? = nil,
        dateKey: String? = nil,
        fetchedAt now: Date
    ) {
        lastFetchAt = now
        cachedObservation = observation
        if let targetIP { cachedTargetIP = targetIP }
        if let dateKey { cachedDateKey = dateKey }
    }

    /// Fetches NCHU Top 1000 using standard OS TLS validation (NG-001).
    /// Rate-limited; cache is keyed by `(targetIP, dateKey)` so IP changes or midnight rollovers
    /// never return stale cross-IP or yesterday's data (N3).
    public func fetchTop1000(targetIP: String, now: Date = Date()) async -> (entry: NCHUTop100Entry?, observation: ProviderUsageObservation) {
        guard targetIP.hasPrefix("140.120.") else {
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable))
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: now)

        if !canFetch(at: now) {
            if let cached = cachedObservation,
               cachedTargetIP == targetIP,
               cachedDateKey == dateStr {
                return (
                    nil,
                    ProviderUsageObservation(
                        rxBytes: cached.rxBytes,
                        txBytes: cached.txBytes,
                        observedAt: cached.observedAt,
                        freshness: freshness(at: now),
                        listingState: cached.listingState
                    )
                )
            }
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable))
        }

        guard let url = URL(string: "https://top100.nchu.edu.tw/nchubody2.php?date=\(dateStr)") else {
            return (nil, ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable))
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
        request.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await getSession().data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable)
                recordObservation(unknown, targetIP: targetIP, dateKey: dateStr, fetchedAt: now)
                return (nil, unknown)
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: big5Encoding) ?? String(data: data, encoding: .utf8) ?? ""
            let parsed = NCHUHTMLParser.parseTop1000WithStatus(html: html, targetIP: targetIP)

            // P0-5: 0 parsed rows means layout changed or malformed HTML -> MUST be `.unknown` / `.unavailable`, never `.fresh`!
            guard parsed.parsedRowCount > 0 else {
                let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable)
                recordObservation(unknown, targetIP: targetIP, dateKey: dateStr, fetchedAt: now)
                return (nil, unknown)
            }

            if let entry = parsed.matchedEntry {
                let obs = ProviderUsageObservation(rxBytes: entry.rxBytes, txBytes: entry.txBytes, observedAt: now, freshness: .fresh, listingState: .exact)
                recordObservation(obs, targetIP: targetIP, dateKey: dateStr, fetchedAt: now)
                return (entry, obs)
            } else {
                // Not on Top 1000 != 0 GB used; mark `.notListed` so QuotaReconciler never turns unknown/stale local into green normal
                let obs = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: now, freshness: .fresh, listingState: .notListed)
                recordObservation(obs, targetIP: targetIP, dateKey: dateStr, fetchedAt: now)
                return (nil, obs)
            }
        } catch {
            let unknown = ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable)
            recordObservation(unknown, targetIP: targetIP, dateKey: dateStr, fetchedAt: now)
            return (nil, unknown)
        }
    }

    /// Rate-limited NCHU IP blocklist check using standard OS TLS validation (NG-001, P0-3).
    /// Cache is keyed by `targetIP` so changing IP within the rate-limit window never leaks another IP's status (Bug #14).
    public func fetchBlocklist(targetIP: String? = nil, now: Date = Date()) async -> NCHUBlockStatus {
        if let last = lastBlocklistFetchAt, now.timeIntervalSince(last) < minIntervalSeconds {
            if let cached = cachedBlockStatus, cachedBlocklistIP == targetIP {
                return cached
            }
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
        }
        guard let url = URL(string: "https://ipblock.nchu.edu.tw/cblocklist_public.php") else {
            return NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
        request.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await getSession().data(for: request)
            lastBlocklistFetchAt = now
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let st = NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
                cachedBlockStatus = st
                cachedBlocklistIP = targetIP
                return st
            }
            let big5Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: big5Encoding) ?? ""
            let st = NCHUHTMLParser.parseBlocklist(html: html, targetIP: targetIP, observedAt: now)
            cachedBlockStatus = st
            cachedBlocklistIP = targetIP
            return st
        } catch {
            lastBlocklistFetchAt = now
            let st = NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: now, freshness: .unknown)
            cachedBlockStatus = st
            cachedBlocklistIP = targetIP
            return st
        }
    }

    public func recordBlocklistForTesting(_ status: NCHUBlockStatus, targetIP: String?, fetchedAt now: Date) {
        lastBlocklistFetchAt = now
        cachedBlockStatus = status
        cachedBlocklistIP = targetIP
    }
}
