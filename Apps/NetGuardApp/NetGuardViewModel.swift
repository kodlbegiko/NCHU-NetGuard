import AppKit
import AppMonitor
import DataStore
import Diagnostics
import Foundation
import NCHUCampusProvider
import NetGuardCore
import NetworkEngine
import Observation
import PredictionEngine
import RecoveryEngine
import TrafficEngine

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case zhHant = "zh-Hant"
    case en = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhHant: return "繁體中文"
        case .en: return "English"
        }
    }
}

public struct LiveTrendPoint: Identifiable, Sendable {
    public let id: Int
    public let rxBytesPerSec: Double
    public let txBytesPerSec: Double
}

public enum NetworkProfileChoice: String, CaseIterable, Identifiable, Sendable {
    case unclassified = "網路歸屬未確認"
    case nchuDormWired = "興大有線宿網 (11 GB)"
    case nchuCampusWifi = "興大校園 Wi-Fi (15 GB)"
    case externalUnmetered = "外部網路 / 熱點 (無上限)"

    public var id: String { rawValue }

    public func title(for lang: AppLanguage) -> String {
        switch (self, lang) {
        case (.unclassified, .zhHant): return "網路歸屬未確認"
        case (.unclassified, .en): return "Unclassified Network"
        case (.nchuDormWired, .zhHant): return "興大有線宿網 (11 GB)"
        case (.nchuDormWired, .en): return "NCHU Dorm Wired (11 GB)"
        case (.nchuCampusWifi, .zhHant): return "興大校園 Wi-Fi (15 GB)"
        case (.nchuCampusWifi, .en): return "NCHU Campus Wi-Fi (15 GB)"
        case (.externalUnmetered, .zhHant): return "外部網路 / 熱點 (無上限)"
        case (.externalUnmetered, .en): return "External / Hotspot (Unmetered)"
        }
    }

    public var ledgerKey: String {
        switch self {
        case .unclassified: return QuotaScope.unclassified.rawValue
        case .nchuDormWired: return QuotaScope.dormWired.rawValue
        case .nchuCampusWifi: return QuotaScope.campusWifi.rawValue
        case .externalUnmetered: return QuotaScope.externalUnmetered.rawValue
        }
    }

    public var quotaProfile: QuotaProfile {
        switch self {
        case .unclassified:
            return QuotaProfile(
                id: "unclassified",
                name: "網路歸屬未確認",
                scope: .unclassified,
                downloadLimitBytes: nil,
                uploadLimitBytes: nil,
                totalLimitBytes: nil
            )
        case .nchuDormWired:
            return .nchuDormWiredBaseline
        case .nchuCampusWifi:
            return .nchuCampusWifiBaseline
        case .externalUnmetered:
            return QuotaProfile(
                id: "external-unmetered",
                name: "外部網路 / 個人熱點（無上限）",
                scope: .externalUnmetered,
                downloadLimitBytes: nil,
                uploadLimitBytes: nil,
                totalLimitBytes: nil
            )
        }
    }
}

@Observable
@MainActor
public final class NetGuardViewModel {
    private let tracker = InterfaceCounterTracker()
    private let campusProvider = NCHUCampusProvider()
    private let speedTestSession = URLSession(configuration: .ephemeral)
    private var store: SQLiteTrafficStore?
    private var timerTask: Task<Void, Never>?
    private var throughputHistory: [ThroughputSample] = []

    public var language: AppLanguage = AppLanguage(rawValue: UserDefaults.standard.string(forKey: "netguard_language") ?? "") ?? .zhHant {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "netguard_language")
        }
    }

    public func t(_ zh: String, _ en: String) -> String {
        language == .en ? en : zh
    }

    private var hasManualProfileOverride: Bool = false
    private var hasLoadedTodayFromSQLite: Bool = false
    private var lastObservedTrackerTotals: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var scopeLedgers: [String: (rx: UInt64, tx: UInt64)] = [:]

    /// Active network profile: starts `.unclassified` until network probe identifies the link (or user overrides).
    public var selectedProfileChoice: NetworkProfileChoice = .unclassified {
        didSet {
            quotaProfile = selectedProfileChoice.quotaProfile
            // Clear provider observation on scope switch so previous scope's campus usage never pollutes new scope (R1)
            if oldValue != selectedProfileChoice {
                providerObservation = nil
                providerObservationScope = nil
                providerObservationIP = nil
            }
            if !isApplyingAutoClassification {
                hasManualProfileOverride = true
            }
            refreshNow()
        }
    }
    private var isApplyingAutoClassification: Bool = false
    public var quotaProfile: QuotaProfile = NetworkProfileChoice.unclassified.quotaProfile
    public var requestedDashboardTab: String = "Overview"

    public var interfaceSummaries: [InterfaceDailySummary] = []
    public var dailyHistoryRows: [DailyTrafficRow] = []
    /// Deduplicated totals across all physical NICs today (all scopes combined).
    public var physicalRxBytes: UInt64 = 0
    public var physicalTxBytes: UInt64 = 0
    /// Isolated ledger totals for the currently active scope only (prevents wired/Wi-Fi mixing).
    public var activeScopeRxBytes: UInt64 = 0
    public var activeScopeTxBytes: UInt64 = 0
    /// Unclassified traffic bucket exposed transparently to UI (N5).
    public var unclassifiedTotalBytes: UInt64 = 0
    public var physicalRxRate: Double = 0
    public var physicalTxRate: Double = 0

    // 60-second rolling dual-line chart buffer (30 points @ 2s interval)
    public var liveTrendPoints: [LiveTrendPoint] = (0..<30).map { LiveTrendPoint(id: $0, rxBytesPerSec: 0, txBytesPerSec: 0) }
    public var peakRateBytesPerSec: Double = 0

    public var reconciledQuota: ReconciledQuotaStatus?
    public var forecast: ForecastResult?
    public var anomaly: AnomalyReport?
    public var appTrafficSummary: AppTrafficSummary?
    public var blockStatus: NCHUBlockStatus?
    public var providerObservation: ProviderUsageObservation?
    private var providerObservationScope: String?
    private var providerObservationIP: String?
    private let providerCacheTTLSeconds: TimeInterval = 300.0
    public var diagnosticsReport: RedactedDiagnosticsReport?
    public var statusBannerMessage: String?
    public var statusBannerIsError: Bool = false
    public var lastUpdatedAt: Date?

    // Live network quality & identity metrics (Ping / Jitter / Loss / Speed Test / IP / Gateway / DNS)
    public var primaryInterfaceName: String = "—"
    public var localIPv4: String = "—"
    public var defaultGateway: String = "—"
    public var dnsServers: [String] = []
    public var pingLatencyMs: Double?
    public var pingJitterMs: Double?
    public var packetLossPercent: Double?
    public var linkQualityScore: LinkQualityScore?
    public var speedTestDownloadMbps: Double?
    public var isRunningSpeedTest: Bool = false
    public var lastSpeedTestAt: Date?
    private let qualityEvaluator = LinkQualityEvaluator()

    // Opt-in automation flags (all default OFF per R4.0/R4.3 safety invariants)
    public var dryRunOnly: Bool = true
    public var autoFailoverEnabled: Bool = false
    public var splitRoutingEnabled: Bool = false
    public var lidGuardEnabled: Bool = false
    public var p2pAutoTerminateEnabled: Bool = false

    public var protectedWorkflows: [ProtectedWorkflow] = [
        ProtectedWorkflow(
            id: "wf-dev",
            name: "開發與 AI 工作流 (Codex / Antigravity / VS Code / Git / SSH)",
            matchKeywords: ["codex", "antigravity", "code", "git", "ssh"],
            optIn: false
        )
    ]

    public var hasPendingRecoverySnapshot: Bool = false
    public var eventLog: [EventRecord] = []

    public init() {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NCHUNetGuard/netguard.sqlite")
        self.store = try? SQLiteTrafficStore(path: dbURL.path)
        refreshNow()
        Task { await loadHistoryAndRefreshProviders() }
        startPolling()
    }

    public func startPolling() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            var tickCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                self?.refreshNow()
                tickCount += 1
                if tickCount % 15 == 0 {
                    await self?.persistTodayToSQLite()
                    await self?.sampleAppTraffic()
                    await self?.probeNetworkQualityAndIdentity()
                    await self?.refreshCampusProviders()
                }
            }
        }
    }

    public func refreshNow() {
        let now = Date()
        let samples = SystemInterfaceReader.readAll(now: now)
        if let archived = tracker.ingest(samples) {
            // Day rolled over: reset per-scope ledgers, provider observation, and baselines for the new day (R1)
            let finishedLedgers = scopeLedgers
            scopeLedgers.removeAll()
            lastObservedTrackerTotals.removeAll()
            providerObservation = nil
            providerObservationScope = nil
            providerObservationIP = nil
            Task {
                await persistRolledOverLedgers(dateKey: archived.dateKey, ledgers: finishedLedgers)
            }
        }

        let summaries = tracker.summaries().values.sorted { lhs, rhs in
            if lhs.kind.isCountedInPhysicalTotal != rhs.kind.isCountedInPhysicalTotal {
                return lhs.kind.isCountedInPhysicalTotal
            }
            return lhs.interfaceName < rhs.interfaceName
        }
        interfaceSummaries = summaries

        // Attribute each physical interface's delta to its OWN scope ledger (prevents wired & Wi-Fi mixing)
        for item in summaries where item.kind.isCountedInPhysicalTotal {
            let prev = lastObservedTrackerTotals[item.interfaceName] ?? (0, 0)
            let dRx = item.rxBytes >= prev.rx ? (item.rxBytes - prev.rx) : 0
            let dTx = item.txBytes >= prev.tx ? (item.txBytes - prev.tx) : 0
            lastObservedTrackerTotals[item.interfaceName] = (item.rxBytes, item.txBytes)

            if dRx > 0 || dTx > 0 {
                let targetKey = ledgerKey(forInterface: item.interfaceName)
                var cur = scopeLedgers[targetKey] ?? (0, 0)
                cur.rx &+= dRx
                cur.tx &+= dTx
                scopeLedgers[targetKey] = cur
            }
        }

        let activeKey = selectedProfileChoice.ledgerKey
        let activeTotals = scopeLedgers[activeKey] ?? (0, 0)
        activeScopeRxBytes = activeTotals.rx
        activeScopeTxBytes = activeTotals.tx
        let unclassTotals = scopeLedgers[QuotaScope.unclassified.rawValue] ?? (0, 0)
        unclassifiedTotalBytes = unclassTotals.rx &+ unclassTotals.tx

        // Combined all-scope physical totals (includes restored SQLite totals from earlier sessions today)
        let combinedAllScopes = scopeLedgers.values.reduce((rx: UInt64(0), tx: UInt64(0))) { acc, v in
            (acc.rx &+ v.rx, acc.tx &+ v.tx)
        }
        physicalRxBytes = combinedAllScopes.rx
        physicalTxBytes = combinedAllScopes.tx
        physicalRxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.rxBytesPerSec }
        physicalTxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.txBytesPerSec }

        // Shift 60s dual-line trend buffer
        var nextPoints = liveTrendPoints
        if nextPoints.count >= 30 {
            nextPoints.removeFirst()
        }
        nextPoints.append(LiveTrendPoint(id: 0, rxBytesPerSec: physicalRxRate, txBytesPerSec: physicalTxRate))
        liveTrendPoints = nextPoints.enumerated().map { idx, pt in
            LiveTrendPoint(id: idx, rxBytesPerSec: pt.rxBytesPerSec, txBytesPerSec: pt.txBytesPerSec)
        }
        peakRateBytesPerSec = liveTrendPoints.reduce(0.0) { max($0, max($1.rxBytesPerSec, $1.txBytesPerSec)) }

        throughputHistory.append(ThroughputSample(timestamp: now, bytesPerSecond: physicalRxRate))
        if throughputHistory.count > 30 {
            throughputHistory.removeFirst(throughputHistory.count - 30)
        }

        let localFreshness: DataFreshness = summaries.contains(where: { $0.kind.isCountedInPhysicalTotal && $0.freshness == .stale })
            ? .stale
            : (summaries.isEmpty ? .unknown : .fresh)

        // Re-evaluate provider observation freshness against TTL + active scope/IP (R1)
        let effectiveProvider: ProviderUsageObservation? = {
            guard let obs = providerObservation,
                  providerObservationScope == activeKey,
                  providerObservationIP == localIPv4 else {
                return nil
            }
            guard let observedAt = obs.observedAt else {
                return ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
            }
            let age = now.timeIntervalSince(observedAt)
            let effFreshness: DataFreshness = (obs.freshness == .fresh && age > providerCacheTTLSeconds) ? .stale : obs.freshness
            return ProviderUsageObservation(rxBytes: obs.rxBytes, txBytes: obs.txBytes, observedAt: observedAt, freshness: effFreshness)
        }()

        // Evaluate quota against ONLY the active scope's isolated ledger (never mixed with secondary NICs)
        let reconciled = QuotaReconciler.reconcile(
            profile: quotaProfile,
            localRxBytes: activeScopeRxBytes,
            localTxBytes: activeScopeTxBytes,
            localFreshness: localFreshness,
            provider: effectiveProvider
        )
        reconciledQuota = reconciled

        if let remDl = reconciled.download.conservativeRemainingBytes {
            forecast = TrafficPredictor.forecastTimeToQuota(remainingBytes: remDl, samples: throughputHistory)
        } else {
            forecast = ForecastResult(estimatedSecondsToQuota: nil, meanBytesPerSecond: nil, confidence: .unknown, reason: "配額未設定或未知")
        }
        anomaly = TrafficPredictor.detectSpikeAnomaly(
            currentBytesPerSecond: physicalRxRate,
            baselineSamples: Array(throughputHistory.dropLast())
        )

        let snapPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".nchu_network_snapshot.json").path
        hasPendingRecoverySnapshot = FileManager.default.fileExists(atPath: snapPath)

        let hasVPN = summaries.contains(where: { $0.kind == .vpnTunnel && ($0.rxBytes > 0 || $0.txBytes > 0) })
        let primaryIface = primaryInterfaceName != "—" ? primaryInterfaceName : summaries.first(where: { $0.kind.isCountedInPhysicalTotal })?.interfaceName
        let inferredReachability: ReachabilityState = {
            if let score = linkQualityScore {
                if score.reachability == .offline && localIPv4 != "—" && defaultGateway != "—" {
                    return .degraded
                }
                return score.reachability
            }
            return (primaryIface != nil) ? .reachable : .offline
        }()
        let netSnap = NetworkSnapshot(
            capturedAt: now,
            primaryInterface: primaryIface,
            interfaces: [],
            defaultGatewayIPv4: defaultGateway == "—" ? nil : defaultGateway,
            dnsServers: dnsServers,
            hasActiveVPN: hasVPN,
            reachability: inferredReachability
        )
        diagnosticsReport = DiagnosticsEngine.evaluate(
            network: netSnap,
            safeModeActive: hasPendingRecoverySnapshot,
            providerFreshness: reconciled.providerFreshness,
            at: now
        )
        lastUpdatedAt = now
    }

    public func loadHistoryAndRefreshProviders() async {
        // CRITICAL: Load today's persisted SQLite totals BEFORE any write so restart never overwrites with (0, 0).
        if !hasLoadedTodayFromSQLite {
            await loadTodayLedgersFromSQLite()
            hasLoadedTodayFromSQLite = true
        }
        await probeNetworkQualityAndIdentity()
        await reloadSQLiteHistory()
        await sampleAppTraffic()
        await refreshCampusProviders()
    }

    /// Queries both NCHU Top 1000 (wired into `providerObservation` for P0-2 & R1) and IP Blocklist (P0-3 & R2).
    public func refreshCampusProviders() async {
        if localIPv4.hasPrefix("140.120.") {
            let result = await campusProvider.fetchTop1000(targetIP: localIPv4)
            providerObservation = result.observation
            providerObservationScope = selectedProfileChoice.ledgerKey
            providerObservationIP = localIPv4
        } else {
            providerObservation = nil
            providerObservationScope = nil
            providerObservationIP = nil
        }
        await refreshCampusBlocklist()
        refreshNow()
    }

    private func ledgerKey(forInterface iface: String) -> String {
        // Before first network probe completes, attribute to "unclassified" instead of externalUnmetered (R6)
        guard primaryInterfaceName != "—" else {
            return NetworkProfileChoice.unclassified.ledgerKey
        }
        if iface == primaryInterfaceName {
            return selectedProfileChoice.ledgerKey
        }
        // Secondary physical interfaces stay isolated in "unclassified" so home Wi-Fi never pollutes campusWifi (R6)
        return NetworkProfileChoice.unclassified.ledgerKey
    }

    private func loadTodayLedgersFromSQLite() async {
        guard let store else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let todayKey = formatter.string(from: Date())
        if let rows = try? await store.fetchRowsForDate(todayKey) {
            for row in rows {
                var cur = scopeLedgers[row.scope] ?? (0, 0)
                // Add persisted bytes to any delta accrued during startup before SQLite load completed (P1-8)
                cur.rx &+= row.rxBytes
                cur.tx &+= row.txBytes
                scopeLedgers[row.scope] = cur
            }
            refreshNow()
        }
    }

    /// Probes default interface, IPv4, gateway, DNS, and Ping/Jitter/Loss (bounded ~200 bytes).
    public func probeNetworkQualityAndIdentity() async {
        let info = await Task.detached(priority: .utility) { () -> (iface: String, ip: String, gw: String, dns: [String], ping: Double?, jitter: Double?, loss: Double?) in
            func run(_ path: String, _ args: [String]) -> String {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                do {
                    try p.run()
                    // Read BEFORE waitUntilExit to avoid 64 KiB pipe buffer deadlock (P1-12)
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    return String(data: data, encoding: .utf8) ?? ""
                } catch {
                    return ""
                }
            }

            // 1. Default route -> interface & gateway
            let routeOut = run("/sbin/route", ["-n", "get", "default"])
            var iface = "—"
            var gw = "—"
            for line in routeOut.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("interface:") {
                    iface = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("gateway:") {
                    gw = trimmed.replacingOccurrences(of: "gateway:", with: "").trimmingCharacters(in: .whitespaces)
                }
            }

            // 2. Local IPv4
            var ip = "—"
            if iface != "—" {
                let ipOut = run("/usr/sbin/ipconfig", ["getifaddr", iface]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !ipOut.isEmpty { ip = ipOut }
            }

            // 3. DNS servers from /etc/resolv.conf
            var dnsList: [String] = []
            if let resolv = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
                for line in resolv.components(separatedBy: .newlines) {
                    let t = line.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("nameserver ") {
                        let addr = t.replacingOccurrences(of: "nameserver ", with: "").trimmingCharacters(in: .whitespaces)
                        if !addr.isEmpty && !dnsList.contains(addr) {
                            dnsList.append(addr)
                        }
                    }
                }
            }

            // 4. Bounded Ping probe (try 1.1.1.1 first, fallback to campus DNS 140.120.1.2)
            func probePing(target: String) -> (avg: Double?, jitter: Double?, loss: Double?) {
                let pingOut = run("/sbin/ping", ["-c", "3", "-i", "0.2", "-W", "1000", target])
                var avgMs: Double?
                var jitterMs: Double?
                var lossPct: Double?
                for line in pingOut.components(separatedBy: .newlines) {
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
                            if metrics.count >= 4 {
                                avgMs = Double(metrics[1])
                                jitterMs = Double(metrics[3])
                            }
                        }
                    }
                }
                return (avgMs, jitterMs, lossPct)
            }

            var pingRes = probePing(target: "1.1.1.1")
            // Fallback to dynamically discovered default gateway (never hardcoded campus IP — R9)
            if pingRes.avg == nil && gw != "—" {
                pingRes = probePing(target: gw)
            }

            return (iface, ip, gw, dnsList, pingRes.avg, pingRes.jitter, pingRes.loss)
        }.value

        let ipChanged = (localIPv4 != info.ip && localIPv4 != "—")
        let gwChanged = (defaultGateway != info.gw && defaultGateway != "—")
        primaryInterfaceName = info.iface
        localIPv4 = info.ip
        defaultGateway = info.gw
        dnsServers = info.dns
        pingLatencyMs = info.ping
        pingJitterMs = info.jitter
        packetLossPercent = info.loss

        if ipChanged || gwChanged {
            providerObservation = nil
            providerObservationScope = nil
            providerObservationIP = nil
            // Reset sticky manual override on network change so moving dorm -> café re-evaluates cleanly (N6)
            hasManualProfileOverride = false
        }

        let probeSample = LinkProbeSample(
            interfaceName: info.iface,
            reachable: info.ping != nil,
            latencyMs: info.ping,
            packetLossRatio: (info.loss ?? 100.0) / 100.0,
            probeBytesUsed: 192,
            sampledAt: Date()
        )
        linkQualityScore = qualityEvaluator.score(probeSample)

        // Auto-classify network profile from real interface + IPv4 unless user manually overrode
        if !hasManualProfileOverride {
            let inferred: NetworkProfileChoice
            if info.ip.hasPrefix("140.120.") && info.iface != "en0" && info.iface != "—" {
                inferred = .nchuDormWired
            } else if info.iface == "en0" && (info.ip.hasPrefix("10.10.") || info.ip.hasPrefix("140.120.")) {
                inferred = .nchuCampusWifi
            } else if info.ip != "—" {
                inferred = .externalUnmetered
            } else {
                inferred = .unclassified
            }
            if selectedProfileChoice != inferred {
                isApplyingAutoClassification = true
                selectedProfileChoice = inferred
                isApplyingAutoClassification = false
            }
        }
        refreshNow()
    }

    /// On-demand bounded speed test (1 MiB Cloudflare download via standard TLS) — never runs automatically.
    public func runSpeedTestNow() async {
        guard !isRunningSpeedTest else { return }
        isRunningSpeedTest = true
        defer { isRunningSpeedTest = false }

        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=1048576") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 8.0)
        req.setValue("NCHU-NetGuard/4.5", forHTTPHeaderField: "User-Agent")

        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (data, response) = try await speedTestSession.data(for: req)
            let elapsed = max(CFAbsoluteTimeGetCurrent() - start, 0.001)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty {
                let mbps = (Double(data.count) * 8.0) / (elapsed * 1_000_000.0)
                speedTestDownloadMbps = mbps
                lastSpeedTestAt = Date()
                statusBannerIsError = false
                statusBannerMessage = language == .en
                    ? String(format: "Speed test complete: %.1f Mbps (1 MiB probe)", mbps)
                    : String(format: "測速完成：下載 %.1f Mbps（消耗 1 MiB 探測流量）", mbps)
            } else {
                statusBannerIsError = true
                statusBannerMessage = t("測速失敗：伺服器回應異常。", "Speed test failed: unexpected HTTP response.")
            }
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t("測速失敗：無法連線或 TLS 驗證失敗。", "Speed test failed: network or TLS verification error.")
        }
    }

    public static func formatDuration(_ seconds: Double, language: AppLanguage = .zhHant) -> String {
        let mins = seconds / 60.0
        if mins < 60 {
            return language == .en
                ? String(format: "~%.0f min", max(1, mins))
                : String(format: "約 %.0f 分鐘", max(1, mins))
        }
        let hours = mins / 60.0
        if hours < 24 {
            return language == .en
                ? String(format: "~%.1f hr", hours)
                : String(format: "約 %.1f 小時", hours)
        }
        return language == .en ? "> 24 hr (Ample)" : "> 24 小時（額度充裕）"
    }

    public func refreshCampusBlocklist() async {
        let ipArg = localIPv4 == "—" ? nil : localIPv4
        let status = await campusProvider.fetchBlocklist(targetIP: ipArg)
        blockStatus = status
        eventLog.insert(
            EventRecord(
                id: UUID().uuidString,
                timestamp: Date(),
                category: .security,
                reason: "Campus blocklist check: \(status.freshness.rawValue)\(status.isBlocked ? " (BLOCKED)" : "")",
                outcome: status.freshness == .fresh ? .succeeded : .unknown
            ),
            at: 0
        )
    }

    public func sampleAppTraffic() async {
        let physTotal = physicalRxBytes &+ physicalTxBytes
        let csv: String = await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
            proc.arguments = ["-P", "-L", "1", "-J", "bytes_in,bytes_out"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                // Read BEFORE waitUntilExit to avoid 64 KiB pipe buffer deadlock on large nettop output (P1-12)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return "" }
                return String(data: data, encoding: .utf8) ?? ""
            } catch {
                return ""
            }
        }.value

        if !csv.isEmpty {
            appTrafficSummary = AppTrafficAggregator.aggregate(nettopCSV: csv, physicalTotalBytes: physTotal)
        }
    }

    public func copyCSVToClipboard() async {
        guard let store else { return }
        if let csv = try? await store.exportDailyCSV(limitDays: 365) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(csv, forType: .string)
            statusBannerIsError = false
            statusBannerMessage = t("已複製近 365 日流量 CSV 至剪貼簿。", "Copied 365-day traffic CSV to clipboard.")
        }
    }

    public func copyRedactedDiagnosticsToClipboard() {
        guard let report = diagnosticsReport else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report), let raw = String(data: data, encoding: .utf8) {
            let safe = DiagnosticsEngine.redactSensitiveText(raw)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(safe, forType: .string)
            statusBannerIsError = false
            statusBannerMessage = t("已複製去識別化診斷報告 JSON 至剪貼簿。", "Copied redacted diagnostics JSON to clipboard.")
        }
    }

    public func toggleWorkflow(id: String) {
        guard let idx = protectedWorkflows.firstIndex(where: { $0.id == id }) else { return }
        let old = protectedWorkflows[idx]
        protectedWorkflows[idx] = ProtectedWorkflow(
            id: old.id,
            name: old.name,
            matchKeywords: old.matchKeywords,
            optIn: !old.optIn,
            expiresAt: old.expiresAt,
            allowDeferNonEssential: old.allowDeferNonEssential
        )
    }

    private func persistTodayToSQLite() async {
        guard hasLoadedTodayFromSQLite, let store else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let todayKey = formatter.string(from: Date())
        for (scopeKey, totals) in scopeLedgers where (totals.rx > 0 || totals.tx > 0) {
            let row = DailyTrafficRow(
                dateKey: todayKey,
                scope: scopeKey,
                rxBytes: totals.rx,
                txBytes: totals.tx
            )
            try? await store.upsertDailyMonotonic(row)
        }
        await reloadSQLiteHistory()
    }

    private func persistRolledOverLedgers(dateKey: String, ledgers: [String: (rx: UInt64, tx: UInt64)]) async {
        guard let store else { return }
        for (scopeKey, totals) in ledgers where (totals.rx > 0 || totals.tx > 0) {
            let row = DailyTrafficRow(
                dateKey: dateKey,
                scope: scopeKey,
                rxBytes: totals.rx,
                txBytes: totals.tx
            )
            try? await store.upsertDailyMonotonic(row)
        }
        await reloadSQLiteHistory()
    }

    private func reloadSQLiteHistory() async {
        guard let store else { return }
        if let rows = try? await store.fetchRecentDays(limitDays: 14) {
            dailyHistoryRows = rows.reversed()
        }
    }

    public var menuBarTitle: String {
        if let dlRem = reconciledQuota?.download.conservativeRemainingBytes {
            let prefix = (reconciledQuota?.localFreshness == .stale) ? "~" : ""
            return String(format: "%@%.2fG", prefix, Double(dlRem) / 1_000_000_000.0)
        }
        return Self.formatBytes(activeScopeRxBytes &+ activeScopeTxBytes)
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 {
            return String(format: "%.2f GiB", b / 1_073_741_824)
        } else if b >= 1_048_576 {
            return String(format: "%.2f MiB", b / 1_048_576)
        } else if b >= 1024 {
            return String(format: "%.0f KiB", b / 1024)
        } else {
            return "\(bytes) B"
        }
    }

    /// Formats throughput in kbps / Mbps matching the reference design.
    public static func formatBitsPerSec(_ bytesPerSec: Double) -> String {
        let bps = bytesPerSec * 8.0
        if bps >= 1_000_000 {
            return String(format: "%.1f Mbps", bps / 1_000_000.0)
        } else if bps >= 1_000 {
            return String(format: "%.0f kbps", bps / 1_000.0)
        } else {
            return String(format: "%.0f bps", bps)
        }
    }

    public static func formatRate(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 {
            return String(format: "%.1f MiB/s", bytesPerSec / 1_048_576)
        } else if bytesPerSec >= 1024 {
            return String(format: "%.0f KiB/s", bytesPerSec / 1024)
        } else {
            return String(format: "%.0f B/s", bytesPerSec)
        }
    }
}
