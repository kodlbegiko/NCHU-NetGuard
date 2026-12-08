import AppKit
import AppMonitor
import DataStore
import Diagnostics
import Foundation
import NCHUCampusProvider
import NetGuardCore
import Observation
import PredictionEngine
import RecoveryEngine
import TrafficEngine

@Observable
@MainActor
public final class NetGuardViewModel {
    private let tracker = InterfaceCounterTracker()
    private let campusProvider = NCHUCampusProvider()
    private var store: SQLiteTrafficStore?
    private var timerTask: Task<Void, Never>?
    private var throughputHistory: [ThroughputSample] = []

    public var quotaProfile: QuotaProfile = .nchuDormWiredBaseline
    public var interfaceSummaries: [InterfaceDailySummary] = []
    public var dailyHistoryRows: [DailyTrafficRow] = []
    public var physicalRxBytes: UInt64 = 0
    public var physicalTxBytes: UInt64 = 0
    public var physicalRxRate: Double = 0
    public var physicalTxRate: Double = 0
    public var reconciledQuota: ReconciledQuotaStatus?
    public var forecast: ForecastResult?
    public var anomaly: AnomalyReport?
    public var appTrafficSummary: AppTrafficSummary?
    public var blockStatus: NCHUBlockStatus?
    public var providerObservation: ProviderUsageObservation?
    public var diagnosticsReport: RedactedDiagnosticsReport?
    public var statusBannerMessage: String?
    public var lastUpdatedAt: Date?

    // Opt-in automation flags (all default OFF per R4.0/R4.3 safety invariants)
    public var dryRunOnly: Bool = true
    public var autoFailoverEnabled: Bool = false
    public var splitRoutingEnabled: Bool = false
    public var lidGuardEnabled: Bool = false
    public var p2pAutoTerminateEnabled: Bool = false

    // Opt-in protected workflows
    public var protectedWorkflows: [ProtectedWorkflow] = [
        ProtectedWorkflow(
            id: "wf-dev",
            name: "Developer & AI Agents (Codex / VS Code / Git / SSH)",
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
                }
            }
        }
    }

    public func refreshNow() {
        let now = Date()
        let samples = SystemInterfaceReader.readAll(now: now)
        if let archived = tracker.ingest(samples) {
            Task {
                await persistArchive(archived)
            }
        }

        let summaries = tracker.summaries().values.sorted { lhs, rhs in
            if lhs.kind.isCountedInPhysicalTotal != rhs.kind.isCountedInPhysicalTotal {
                return lhs.kind.isCountedInPhysicalTotal
            }
            return lhs.interfaceName < rhs.interfaceName
        }
        interfaceSummaries = summaries

        let totals = tracker.physicalTotals()
        physicalRxBytes = totals.rxBytes
        physicalTxBytes = totals.txBytes
        physicalRxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.rxBytesPerSec }
        physicalTxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.txBytesPerSec }

        // Keep rolling window of 30 samples for PredictionEngine
        throughputHistory.append(ThroughputSample(timestamp: now, bytesPerSecond: physicalRxRate))
        if throughputHistory.count > 30 {
            throughputHistory.removeFirst(throughputHistory.count - 30)
        }

        let localFreshness: DataFreshness = summaries.contains(where: { $0.kind.isCountedInPhysicalTotal && $0.freshness == .stale })
            ? .stale
            : (summaries.isEmpty ? .unknown : .fresh)

        let reconciled = QuotaReconciler.reconcile(
            profile: quotaProfile,
            localRxBytes: physicalRxBytes,
            localTxBytes: physicalTxBytes,
            localFreshness: localFreshness,
            provider: providerObservation
        )
        reconciledQuota = reconciled

        if let remDl = reconciled.download.conservativeRemainingBytes {
            forecast = TrafficPredictor.forecastTimeToQuota(remainingBytes: remDl, samples: throughputHistory)
        } else {
            forecast = ForecastResult(estimatedSecondsToQuota: nil, meanBytesPerSecond: nil, confidence: .unknown, reason: "Remaining budget unknown")
        }
        anomaly = TrafficPredictor.detectSpikeAnomaly(
            currentBytesPerSecond: physicalRxRate,
            baselineSamples: Array(throughputHistory.dropLast())
        )

        let snapPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".nchu_network_snapshot.json").path
        hasPendingRecoverySnapshot = FileManager.default.fileExists(atPath: snapPath)

        let hasVPN = summaries.contains(where: { $0.kind == .vpnTunnel && ($0.rxBytes > 0 || $0.txBytes > 0) })
        let primaryIface = summaries.first(where: { $0.kind.isCountedInPhysicalTotal })?.interfaceName
        let netSnap = NetworkSnapshot(
            capturedAt: now,
            primaryInterface: primaryIface,
            interfaces: [],
            defaultGatewayIPv4: nil,
            dnsServers: ["system"],
            hasActiveVPN: hasVPN,
            reachability: primaryIface == nil ? .offline : .reachable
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
        await persistTodayToSQLite()
        await reloadSQLiteHistory()
        await sampleAppTraffic()
        await refreshCampusBlocklist()
    }

    public func refreshCampusBlocklist() async {
        let status = await campusProvider.fetchBlocklist()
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
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return "" }
                return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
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
            statusBannerMessage = "Copied 365-day CSV to clipboard."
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
            statusBannerMessage = "Copied redacted diagnostics JSON to clipboard."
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
        guard let store else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let todayKey = formatter.string(from: Date())
        let row = DailyTrafficRow(
            dateKey: todayKey,
            scope: quotaProfile.scope.rawValue,
            rxBytes: physicalRxBytes,
            txBytes: physicalTxBytes
        )
        try? await store.upsertDaily(row)
        await reloadSQLiteHistory()
    }

    private func persistArchive(_ archive: DailyTrafficArchive) async {
        guard let store else { return }
        let row = DailyTrafficRow(
            dateKey: archive.dateKey,
            scope: quotaProfile.scope.rawValue,
            rxBytes: archive.physicalRxBytes,
            txBytes: archive.physicalTxBytes
        )
        try? await store.upsertDaily(row)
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
            return String(format: "%.2fG", Double(dlRem) / 1_073_741_824.0)
        }
        return "NetGuard"
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 {
            return String(format: "%.2f GiB", b / 1_073_741_824)
        } else if b >= 1_048_576 {
            return String(format: "%.1f MiB", b / 1_048_576)
        } else if b >= 1024 {
            return String(format: "%.0f KiB", b / 1024)
        } else {
            return "\(bytes) B"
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
