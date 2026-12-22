import AppKit
import AppMonitor
import CoreGraphics
import DataStore
import Diagnostics
import Foundation
import IOKit
import NCHUCampusProvider
import NetGuardCore
import Network
import NetworkEngine
import Observation
import PlatformAdapters
import PolicyEngine
import PowerGuard
import PredictionEngine
import RecoveryEngine
import TrafficEngine
import WorkflowGuard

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

public enum TrafficHistoryState: Equatable, Sendable {
    case loading
    case unavailable
    case loaded(DailyTrafficHistory)
}

@Observable
@MainActor
public final class NetGuardViewModel {
    private let tracker = InterfaceCounterTracker()
    private let campusProvider = NCHUCampusProvider()
    @ObservationIgnored private var _speedTestSession: URLSession?
    private let networkAdapter = MacOSNetworkAdapter()
    private let snapshotStore: FileRecoverySnapshotStore
    private let recoveryCoordinator: TransactionalRecoveryCoordinator
    @ObservationIgnored private var store: SQLiteTrafficStore?
    @ObservationIgnored nonisolated(unsafe) private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var throughputHistory = MeasuredThroughputHistory()
    @ObservationIgnored private var lastAutoFailoverAttemptAt: Date?
    @ObservationIgnored private var isSystemAsleep: Bool = false
    @ObservationIgnored private var isDisplayAsleep: Bool = false
    @ObservationIgnored private var lastPowerAdvisoryAt: Date?
    @ObservationIgnored private var activeVisibleSurfaces: Int = 0
    @ObservationIgnored nonisolated(unsafe) private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSignature: String = ""
    @ObservationIgnored private var lastPingAt: Date?
    @ObservationIgnored private var checkpointSchedule = LedgerCheckpointSchedule()
    public private(set) var ledgerPersistenceIssue: String?
    @ObservationIgnored private var lastProviderRefreshAt: Date = Date()
    @ObservationIgnored private var lastProbeAt: Date = Date()
    @ObservationIgnored private var lastPowerCheckAt: Date = Date()
    @ObservationIgnored private var isPersistingInFlight: Bool = false
    @ObservationIgnored private var isProviderRefreshInFlight: Bool = false
    @ObservationIgnored private var isPowerEvalInFlight: Bool = false
    @ObservationIgnored private var isProbeInFlight: Bool = false
    @ObservationIgnored nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var liveTrend = LiveRateTrend()
    @ObservationIgnored private var lastSparklineSignature: MenuBarSparklineRenderer.RenderSignature?
    @ObservationIgnored private let samplerQueue = DispatchQueue(label: "tw.edu.nchu.netguard.sampler", qos: .utility)
    @ObservationIgnored private let snapshotFilePath: String = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".nchu_network_snapshot.json").path

    private func getSpeedTestSession() -> URLSession {
        if let s = _speedTestSession { return s }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        let s = URLSession(configuration: cfg)
        _speedTestSession = s
        return s
    }

    /// Stored menu bar title & sparkline image pushed directly to AppKit NSStatusItem (zero SwiftUI MenuBarExtra churn).
    @ObservationIgnored public private(set) var menuBarTitle: String = "—"
    @ObservationIgnored public private(set) var menuBarImage: NSImage?
    @ObservationIgnored public var onMenuBarVisualUpdate: ((MenuBarDisplayStyle, String, NSImage?) -> Void)?

    public func emitCurrentMenuBarVisual() {
        updateMenuBarImage(quotaTitle: menuBarTitle, forceNotify: true)
    }

    private func resetLiveTrafficTrend() {
        tracker.invalidateLiveRateContinuity()
        liveTrend = LiveRateTrend()
        liveRateSnapshot = LiveRateSnapshot()
        liveTrendPoints = []
        emitCurrentMenuBarVisual()
    }

    public var menuBarStyle: MenuBarDisplayStyle = MenuBarDisplayStyle(
        rawValue: UserDefaults.standard.string(forKey: "netguard_menubar_style") ?? ""
    ) ?? .sparklineSpeed {
        didSet {
            UserDefaults.standard.set(menuBarStyle.rawValue, forKey: "netguard_menubar_style")
            lastSparklineSignature = nil
            emitCurrentMenuBarVisual()
        }
    }

    public func beginUISurface() {
        let wasHidden = (activeVisibleSurfaces == 0)
        activeVisibleSurfaces += 1
        refreshNow()
        if wasHidden {
            let now = Date()
            let stalePing = lastPingAt.map { now.timeIntervalSince($0) > 45.0 } ?? true
            if stalePing {
                Task { await probeNetworkQualityAndIdentity(includePing: true) }
            }
            if now.timeIntervalSince(lastPowerCheckAt) >= 60.0 {
                lastPowerCheckAt = now
                Task { await evaluatePowerAndWorkflows() }
            }
        }
    }

    public func endUISurface() {
        activeVisibleSurfaces = max(0, activeVisibleSurfaces - 1)
        if activeVisibleSurfaces == 0 {
            throughputHistory.removeAll()
            forecast = nil
            anomaly = nil
        }
    }

    public var language: AppLanguage = AppLanguage(rawValue: UserDefaults.standard.string(forKey: "netguard_language") ?? "") ?? .zhHant {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "netguard_language")
        }
    }

    public var retentionDays: Int = {
        let saved = UserDefaults.standard.integer(forKey: "netguard_retention_days")
        return saved > 0 ? saved : 90
    }() {
        didSet {
            UserDefaults.standard.set(retentionDays, forKey: "netguard_retention_days")
        }
    }
    public var legacyMigrationStatus: String?

    /// Shared execution mode label consumed by both MenuBarContentView and MainDashboardView (N1).
    public var executionModeLabel: String {
        if isInSafeMode {
            return t("Safe Mode（已鎖定修改）", "Safe Mode (Mutations Blocked)")
        }
        if autoFailoverEnabled && automationAuthorized && !dryRunOnly {
            return t("自動化已授權（Live）", "Automation Live (Authorized)")
        }
        if autoFailoverEnabled || lidGuardEnabled {
            return t("策略預演（Dry-Run）", "Dry-Run Preview")
        }
        return t("僅觀察模式 (Observe-Only)", "Observe-Only Mode")
    }

    public func t(_ zh: String, _ en: String) -> String {
        language == .en ? en : zh
    }

    @ObservationIgnored private var hasManualLedgerSelection: Bool = false
    @ObservationIgnored private var canRestoreLedger: Bool = false
    @ObservationIgnored private var isSamplingInFlight: Bool = false
    @ObservationIgnored private let historyMaintenance = LocalHistoryMaintenance()
    private var isDeletingAllData: Bool { historyMaintenance.activeOperation == .eraseHistory }
    public var isLocalHistoryMaintenanceBusy: Bool { historyMaintenance.activeOperation != nil }
    @ObservationIgnored private var storageGeneration: UInt64 = 0
    @ObservationIgnored private var lastObservedTrackerTotals: [String: (rx: UInt64, tx: UInt64)] = [:]
    @ObservationIgnored private var scopedLedger = ScopedDailyLedger()
    @ObservationIgnored private var counterDayBoundary = CounterDayBoundary()
    @ObservationIgnored private var isPreparingForTermination = false
    @ObservationIgnored private var eligibleQuotaNotices: [QuotaNotificationCandidate] = []
    @ObservationIgnored private var acceptedQuotaTiersThisSession: [String: Int] = [:]
    @ObservationIgnored private var deliveringQuotaNotices = false
    @ObservationIgnored private var lastQuotaNoticeCheckUptime: TimeInterval = 0
    public private(set) var quotaNoticesEnabled = UserDefaults.standard.bool(forKey: "netguard_enable_local_quota_notices")
    public private(set) var quotaNoticeStatus: String?
    public private(set) var quotaNoticePermissionPending = false
    public private(set) var quotaNoticePreviewPending = false
    @ObservationIgnored private var lastQuotaNoticePreviewUptime: TimeInterval?
    @ObservationIgnored private let maxEventLogSize: Int = 200

    /// Selected ledger is a view only. The detected link determines where bytes are written.
    public var selectedProfileChoice: NetworkProfileChoice = .unclassified {
        didSet {
            if !isApplyingAutoClassification { hasManualLedgerSelection = true }
            guard oldValue != selectedProfileChoice else { return }
            quotaProfile = selectedProfileChoice.quotaProfile
            reconciledQuota = nil
            throughputHistory.removeAll()
            forecast = nil
            anomaly = nil
            refreshNow()
        }
    }
    @ObservationIgnored private var isApplyingAutoClassification: Bool = false
    public private(set) var detectedProfileChoice: NetworkProfileChoice = .unclassified
    public private(set) var quotaProfile: QuotaProfile = NetworkProfileChoice.unclassified.quotaProfile

    public func followDetectedLedger() {
        hasManualLedgerSelection = false
        applyDetectedLedger(detectedProfileChoice)
    }

    private func applyDetectedLedger(_ choice: NetworkProfileChoice) {
        detectedProfileChoice = choice
        guard !hasManualLedgerSelection, selectedProfileChoice != choice else { return }
        isApplyingAutoClassification = true
        selectedProfileChoice = choice
        isApplyingAutoClassification = false
    }
    public var requestedDashboardTab: String = "Overview"

    public var interfaceSummaries: [InterfaceDailySummary] = []
    public private(set) var trafficHistory: TrafficHistoryState = .loading
    @ObservationIgnored private var historyRequest: UInt64 = 0
    /// Deduplicated totals across all physical NICs today (all scopes combined).
    public var physicalRxBytes: UInt64 = 0
    public var physicalTxBytes: UInt64 = 0
    /// Isolated ledger totals for the currently active scope only (prevents wired/Wi-Fi mixing).
    public var activeScopeRxBytes: UInt64 = 0
    public var activeScopeTxBytes: UInt64 = 0
    /// Unclassified traffic bucket exposed transparently to UI (N5).
    public var unclassifiedTotalBytes: UInt64 = 0
    public var crossDayUnassignedBytes: UInt64 = 0
    public private(set) var liveRateSnapshot = LiveRateSnapshot()
    public private(set) var liveTrendPoints: [LiveRateTrend.Point] = []
    public var peakRateBytesPerSec: Double? {
        liveTrendPoints.reduce(nil as Double?) { peak, point in
            max(peak ?? 0, point.rate.rxBytesPerSecond, point.rate.txBytesPerSecond)
        }
    }

    public var reconciledQuota: ReconciledQuotaStatus?
    public var forecast: ForecastResult?
    public var anomaly: AnomalyReport?
    public var appTrafficSummary: AppTrafficSummary?
    public var blockStatus: NCHUBlockStatus?
    @ObservationIgnored private var blockStatusIP: String?
    @ObservationIgnored private var blockStatusDateKey: String?
    public var providerObservation: ProviderUsageObservation?
    @ObservationIgnored private var providerObservationScope: String?
    @ObservationIgnored private var providerObservationIP: String?
    @ObservationIgnored private var providerObservationDateKey: String?
    @ObservationIgnored private let providerCacheTTLSeconds: TimeInterval = 300.0
    public var diagnosticsReport: RedactedDiagnosticsReport?
    public var statusBannerMessage: String?
    public var statusBannerIsError: Bool = false
    public var lastUpdatedAt: Date?

    // Live network quality & identity metrics (Ping / Jitter / Loss / Speed Test / IP / Gateway / DNS)
    public var primaryInterfaceName: String = "—"
    public var localIPv4: String = "—"
    public var defaultGateway: String = "—"
    public var dnsServers: [String] = []
    public var classificationConfidence: ClassificationConfidence = .unknown
    @ObservationIgnored private var discoveredWifiDevice: String?
    @ObservationIgnored private var scopeAttribution = InterfaceScopeAttribution()
    @ObservationIgnored private var wifiLinkEvidence = WiFiLinkEvidence()
    @ObservationIgnored private var wifiLinkMonitor: WiFiLinkMonitor?
    @ObservationIgnored private var wifiIdentityPermission: WiFiIdentityPermission?
    @ObservationIgnored private var wifiPermissionAllowsEvidence = false
    public private(set) var wifiIdentityPermissionMessage: String?
    @ObservationIgnored private var lastWiFiVerificationUptime: TimeInterval = 0
    @ObservationIgnored private var checkingWiFiIdentity = false
    @ObservationIgnored private var pendingWiFiRefresh: Task<Void, Never>?
    private static let wifiEvidenceLifetimeSeconds: TimeInterval = 25
    @ObservationIgnored private var policyScopeFreshness: DataFreshness = .unknown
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
    public var automationAuthorized: Bool = false
    public var autoFailoverEnabled: Bool = false
    public var splitRoutingEnabled: Bool = false
    public var lidGuardEnabled: Bool = false
    public var p2pAutoTerminateEnabled: Bool = false

    // Live R5.0 orchestration & recovery state
    public var isInSafeMode: Bool = false
    public var latestPolicyDecision: PolicyDecision?
    public var latestPowerRecommendation: PowerGuardRecommendation = .normal
    public var activeProtectedWorkflowNames: [String] = []
    public var lastAutomationSummary: String?
    public var isRunningAutomationStep: Bool = false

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
        let snapURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".nchu_network_snapshot.json")
        let snapStore = FileRecoverySnapshotStore(fileURL: snapURL)
        let coordinator = TransactionalRecoveryCoordinator(adapter: networkAdapter, snapshotStore: snapStore)
        self.snapshotStore = snapStore
        self.recoveryCoordinator = coordinator

        // Observe real macOS sleep/wake and screen sleep/wake notifications for PowerStateCoordinator (A1)
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isSystemAsleep = true }
            },
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSystemAsleep = false
                    self.isDisplayAsleep = false
                    self.resetLiveTrafficTrend()
                    self.invalidateDetectedScopes()
                    await self.probeNetworkQualityAndIdentity(includePing: false)
                }
            },
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isDisplayAsleep = true }
            },
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isDisplayAsleep = false }
            }
        ]

        // Restore persisted protected workflow opt-ins (P2)
        if let savedIDs = UserDefaults.standard.stringArray(forKey: "netguard_optin_workflow_ids") {
            let optInSet = Set(savedIDs)
            self.protectedWorkflows = self.protectedWorkflows.map { wf in
                ProtectedWorkflow(
                    id: wf.id,
                    name: wf.name,
                    matchKeywords: wf.matchKeywords,
                    optIn: optInSet.contains(wf.id),
                    expiresAt: wf.expiresAt,
                    allowDeferNonEssential: wf.allowDeferNonEssential
                )
            }
        }

        if UserDefaults.standard.bool(forKey: "netguard_previous_exit_unconfirmed") {
            statusBannerMessage = t("上次退出前最後一次存檔未能確認，日帳可能不完整。", "The final save before the previous quit was not confirmed; recorded totals may be incomplete.")
            statusBannerIsError = true
        }
        refreshNow()
        startNetworkPathMonitor()
        let wifiMonitor = WiFiLinkMonitor { [weak self] interface in
            Task { @MainActor [weak self] in self?.wifiAssociationChanged(interface) }
        }
        wifiLinkMonitor = wifiMonitor
        wifiMonitor.start()
        Task { await loadHistoryAndRefreshProviders() }
        startPolling()
    }

    deinit {
        timerTask?.cancel()
        pathMonitor?.cancel()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
        }
    }

    private func startNetworkPathMonitor() {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "tw.edu.nchu.netguard.pathmonitor", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] path in
            let sig = "\(path.status)|\(path.availableInterfaces.map(\.name).sorted().joined(separator: ","))"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let changed = !self.lastPathSignature.isEmpty && self.lastPathSignature != sig
                self.lastPathSignature = sig
                if changed {
                    self.invalidateDetectedScopes()
                    await self.probeNetworkQualityAndIdentity(includePing: self.activeVisibleSurfaces > 0)
                }
            }
        }
        monitor.start(queue: queue)
        self.pathMonitor = monitor
    }

    public func startPolling() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                let sleepSec: Int = await MainActor.run {
                    guard let self else { return 5 }
                    if self.activeVisibleSurfaces > 0 { return 2 }
                    return self.menuBarStyle == .compactQuota ? 5 : 3
                }
                // Timer coalescing (400ms tolerance) enables Apple Silicon low-power idle batching
                try? await Task.sleep(for: .seconds(sleepSec), tolerance: .milliseconds(400))
                guard !Task.isCancelled else { break }
                await self?.refreshAsync()

                // Non-blocking background scheduling: slow SQLite/HTTPS/power/ping jobs NEVER stall live throughput sampling,
                // and per-job in-flight guards prevent overlapping runs of the same job kind.
                let now = Date()
                await MainActor.run { [weak self] in
                    guard let self, !self.isPreparingForTermination else { return }
                    let uiOpen = self.activeVisibleSurfaces > 0
                    let uptime = ProcessInfo.processInfo.systemUptime
                    if !self.checkingWiFiIdentity && uptime - self.lastWiFiVerificationUptime >= 12 {
                        self.lastWiFiVerificationUptime = uptime
                        Task { [weak self] in await self?.checkWiFiIdentityOnly() }
                    }

                    if self.quotaNoticesEnabled && !self.deliveringQuotaNotices &&
                        !self.eligibleQuotaNotices.isEmpty && uptime - self.lastQuotaNoticeCheckUptime >= 20 {
                        self.lastQuotaNoticeCheckUptime = uptime
                        Task { [weak self] in await self?.deliverQuotaNotices() }
                    }

                    if self.checkpointSchedule.isDue(at: uptime) {
                        Task { [weak self] in await self?.checkpointLedger() }
                    }

                    let providerInterval: TimeInterval = uiOpen ? 60.0 : 180.0
                    if !self.isProviderRefreshInFlight && now.timeIntervalSince(self.lastProviderRefreshAt) >= providerInterval {
                        self.lastProviderRefreshAt = now
                        self.isProviderRefreshInFlight = true
                        Task { [weak self] in
                            guard let self else { return }
                            defer { self.isProviderRefreshInFlight = false }
                            await self.refreshCampusProviders(manual: false)
                        }
                    }

                    let powerActive = uiOpen || self.lidGuardEnabled || self.autoFailoverEnabled
                    let powerInterval: TimeInterval = (self.lidGuardEnabled || uiOpen) ? 60.0 : 120.0
                    if powerActive && !self.isPowerEvalInFlight && now.timeIntervalSince(self.lastPowerCheckAt) >= powerInterval {
                        self.lastPowerCheckAt = now
                        self.isPowerEvalInFlight = true
                        Task { [weak self] in
                            guard let self else { return }
                            defer { self.isPowerEvalInFlight = false }
                            await self.evaluatePowerAndWorkflows()
                            await self.evaluateAutomatedFailoverIfNeeded()
                        }
                    }

                    if uiOpen && !self.isProbeInFlight && now.timeIntervalSince(self.lastProbeAt) >= 120.0 {
                        self.lastProbeAt = now
                        self.isProbeInFlight = true
                        Task { [weak self] in
                            guard let self else { return }
                            defer { self.isProbeInFlight = false }
                            await self.probeNetworkQualityAndIdentity(includePing: true)
                        }
                    }
                }
            }
        }
    }

    public func refreshNow() {
        guard !isPreparingForTermination else { return }
        Task { [weak self] in
            await self?.refreshAsync()
        }
    }

    /// Reads 64-bit `sysctl` counters and checks snapshot file on a single reusable utility queue (zero Task.detached churn),
    /// using POSIX `lstat` so `EACCES`/`EPERM` is never misclassified as absent.
    public func refreshAsync() async {
        guard !isSamplingInFlight, !isDeletingAllData else { return }
        isSamplingInFlight = true
        defer { isSamplingInFlight = false }
        let generation = storageGeneration
        let snapPath = snapshotFilePath
        let queue = samplerQueue
        let bg: (samples: [RawInterfaceSample], hasSnap: Bool, date: Date) = await withCheckedContinuation { cont in
            queue.async {
                let now = Date()
                let samples = SystemInterfaceReader.readAll(now: now)
                var st = stat()
                let hasSnap = (lstat(snapPath, &st) == 0) || (errno != ENOENT)
                cont.resume(returning: (samples, hasSnap, now))
            }
        }
        guard generation == storageGeneration, !isDeletingAllData else { return }
        processSamples(bg.samples, hasPendingSnapshot: bg.hasSnap, at: bg.date)
    }

    private func processSamples(_ samples: [RawInterfaceSample], hasPendingSnapshot: Bool, at now: Date) {
        let todayKey = tracker.dateKey(for: now)
        let dayChanged = scopedLedger.startDay(todayKey)
        tracker.ingest(samples, at: now)
        if dayChanged {
            // A missing counter read does not defer the calendar day transition.
            lastObservedTrackerTotals.removeAll()
            throughputHistory.removeAll()
            acceptedQuotaTiersThisSession.removeAll()
            providerObservation = nil
            providerObservationScope = nil
            providerObservationIP = nil
            providerObservationDateKey = nil
            blockStatus = nil
            blockStatusIP = nil
            blockStatusDateKey = nil
            if canRestoreLedger && !isPreparingForTermination {
                Task { [weak self] in
                    guard let self else { return }
                    if self.activeVisibleSurfaces > 0 { await self.reloadSQLiteHistory() }
                    await self.checkpointLedger(immediate: true)
                }
            }
        }

        let summaries = tracker.summaries().values.sorted { lhs, rhs in
            if lhs.kind.isCountedInPhysicalTotal != rhs.kind.isCountedInPhysicalTotal {
                return lhs.kind.isCountedInPhysicalTotal
            }
            return lhs.interfaceName < rhs.interfaceName
        }

        if let wifi = discoveredWifiDevice, scopeAttribution.scope(for: wifi) != .unclassified,
           !wifiLinkEvidence.isCurrent(at: ProcessInfo.processInfo.systemUptime, maxAge: Self.wifiEvidenceLifetimeSeconds) {
            invalidateWiFiAssociation(wifi, refresh: false)
        }
        let sampledInterfaces = Set(samples.map(\.interfaceName))
        let crossingDay = counterDayBoundary.interfacesCrossingDay(endingOn: todayKey, sampledInterfaces: sampledInterfaces)
        let stableInterfaces = scopeAttribution.stableInterfaces(in: sampledInterfaces).subtracting(crossingDay)

        // Attribute each physical interface's delta to its OWN scope ledger (prevents wired & Wi-Fi mixing)
        for item in summaries where item.kind.isCountedInPhysicalTotal {
            let prev = lastObservedTrackerTotals[item.interfaceName] ?? (0, 0)
            let dRx = item.rxBytes >= prev.rx ? (item.rxBytes - prev.rx) : 0
            let dTx = item.txBytes >= prev.tx ? (item.txBytes - prev.tx) : 0
            lastObservedTrackerTotals[item.interfaceName] = (item.rxBytes, item.txBytes)

            if dRx > 0 || dTx > 0 {
                let key: String
                if crossingDay.contains(item.interfaceName) {
                    key = CounterDayBoundary.unassignedScope
                } else {
                    key = (stableInterfaces.contains(item.interfaceName) ? scopeAttribution.scope(for: item.interfaceName) : .unclassified).rawValue
                }
                scopedLedger.record(scope: key, bytes: .init(rx: dRx, tx: dTx))
            }
        }

        let activeScope = quotaProfile.scope
        let activeKey = activeScope.rawValue
        let scopeLedgers = scopedLedger.totals
        let activeTotals = scopeLedgers[activeKey] ?? ScopedTrafficBytes()
        let unclassTotals = scopeLedgers[QuotaScope.unclassified.rawValue] ?? ScopedTrafficBytes()
        let newUnclass = unclassTotals.rx &+ unclassTotals.tx

        // Combined all-scope physical totals (includes restored SQLite totals from earlier sessions today)
        let crossDay = scopeLedgers[CounterDayBoundary.unassignedScope] ?? ScopedTrafficBytes()
        let combinedAllScopes = scopeLedgers.filter { $0.key != CounterDayBoundary.unassignedScope }.values
            .reduce(into: ScopedTrafficBytes()) { totals, bytes in totals = totals.adding(bytes) }
        let liveRates = tracker.liveRates(includeInterfaces: activeVisibleSurfaces > 0)
        let hasRestoredHistory = store != nil && !scopedLedger.needsRestore
        let activeCounter = scopeAttribution.observe(
            activeScope, summaries: summaries, sampledInterfaces: stableInterfaces, hasRestoredHistory: hasRestoredHistory
        )
        let measuredScopeRxRate: Double? = activeVisibleSurfaces > 0 && activeCounter.freshness == .fresh
            ? scopeAttribution.measuredDownloadRate(for: activeScope, sampledInterfaces: sampledInterfaces,
                                                    stableInterfaces: stableInterfaces, byInterface: liveRates.byInterface)
            : nil
        if quotaNoticesEnabled, !isPreparingForTermination {
            // Evaluate both ledgers independently; the dashboard's selection is irrelevant.
            let profiles: [QuotaProfile] = [.nchuDormWiredBaseline, .nchuCampusWifiBaseline]
            eligibleQuotaNotices = profiles.flatMap { profile in
                let observation = scopeAttribution.observe(
                    profile.scope, summaries: summaries, sampledInterfaces: stableInterfaces,
                    hasRestoredHistory: hasRestoredHistory
                )
                return QuotaNotificationPlanner.candidates(
                    dayKey: todayKey, profile: profile, used: scopeLedgers[profile.scope.rawValue] ?? ScopedTrafficBytes(),
                    freshness: observation.freshness
                )
            }
        } else {
            eligibleQuotaNotices = []
        }

        throughputHistory.record(measuredScopeRxRate, at: now)

        // Re-evaluate provider observation freshness against TTL + active scope/IP/date (R1 + race guard)
        if let bsIP = blockStatusIP, (bsIP != localIPv4 || blockStatusDateKey != todayKey) {
            blockStatus = nil
            blockStatusIP = nil
            blockStatusDateKey = nil
        } else if let status = blockStatus {
            let aged = status.assessed(at: now, maxAgeSeconds: providerCacheTTLSeconds)
            if aged != status { blockStatus = aged }
        }
        let policyProfile = detectedProfileChoice.quotaProfile
        let effectiveProvider: ProviderUsageObservation? = {
            guard let obs = providerObservation,
                  providerObservationScope == policyProfile.scope.rawValue,
                  providerObservationIP == localIPv4,
                  providerObservationDateKey == todayKey else {
                return nil
            }
            guard let observedAt = obs.observedAt else {
                return ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown, listingState: .unavailable)
            }
            let age = now.timeIntervalSince(observedAt)
            let effFreshness: DataFreshness
            if age < 0 {
                effFreshness = .unknown
            } else {
                effFreshness = (obs.freshness == .fresh && age > providerCacheTTLSeconds) ? .stale : obs.freshness
            }
            return ProviderUsageObservation(
                rxBytes: obs.rxBytes,
                txBytes: obs.txBytes,
                observedAt: observedAt,
                freshness: effFreshness,
                listingState: obs.listingState
            )
        }()

        // Evaluate quota against ONLY the active scope's isolated ledger (never mixed with secondary NICs)
        let reconciled = QuotaReconciler.reconcile(
            profile: quotaProfile,
            localRxBytes: activeTotals.rx,
            localTxBytes: activeTotals.tx,
            localFreshness: activeCounter.freshness,
            provider: activeScope == policyProfile.scope ? effectiveProvider : nil,
            providerComparisonVerified: false
        )

        // A missing sample still advances the chart clock without becoming 0 bps.
        liveTrend.record(liveRates.physical, uptime: samples.first?.monotonicSeconds ?? ProcessInfo.processInfo.systemUptime)

        // Compute compact menu bar title and only notify SwiftUI when the string actually changes
        let nextMenuBarTitle: String = {
            if let dlRem = reconciled.download.conservativeRemainingBytes {
                let prefix = reconciled.download.isLowerBoundEstimate ? "~" : ""
                return String(format: "%@%.2fG", prefix, Double(dlRem) / Double(QuotaProfile.bytesPerBinaryGiB))
            }
            if activeCounter.freshness == .unknown { return "—" }
            return Self.formatBytes(activeTotals.rx &+ activeTotals.tx)
        }()
        let titleChanged = (menuBarTitle != nextMenuBarTitle)
        if titleChanged {
            menuBarTitle = nextMenuBarTitle
        }
        if menuBarStyle == .compactQuota {
            if titleChanged {
                onMenuBarVisualUpdate?(.compactQuota, nextMenuBarTitle, nil)
            }
        } else {
            updateMenuBarImage(quotaTitle: nextMenuBarTitle)
        }

        // Always keep PolicyEvaluator & SafeMode snapshot flag fresh even while UI is hidden
        if hasPendingRecoverySnapshot != hasPendingSnapshot {
            hasPendingRecoverySnapshot = hasPendingSnapshot
        }
        let policyRules = buildActivePolicyRules()
        let activeOptInWorkflows = protectedWorkflows.filter { wf in
            wf.isActive(at: now) && activeProtectedWorkflowNames.contains(wf.name)
        }
        // Automatic decisions follow the detected link, never the ledger opened by the user.
        let policyQuota: ReconciledQuotaStatus
        if policyProfile.scope == activeScope {
            policyQuota = reconciled
        } else {
            let counts = scopeLedgers[policyProfile.scope.rawValue] ?? ScopedTrafficBytes()
            let counter = scopeAttribution.observe(
                policyProfile.scope, summaries: summaries, sampledInterfaces: stableInterfaces, hasRestoredHistory: hasRestoredHistory
            )
            policyQuota = QuotaReconciler.reconcile(
                profile: policyProfile, localRxBytes: counts.rx, localTxBytes: counts.tx,
                localFreshness: counter.freshness, provider: effectiveProvider, providerComparisonVerified: false
            )
        }
        policyScopeFreshness = policyQuota.localFreshness
        let newPolicyDecision = PolicyEvaluator.evaluate(
            rules: policyRules,
            quotaStatus: policyQuota,
            activeWorkflows: activeOptInWorkflows,
            at: now,
            dryRunOnly: dryRunOnly
        )
        if latestPolicyDecision?.actionKind != newPolicyDecision.actionKind ||
            latestPolicyDecision?.reason != newPolicyDecision.reason {
            latestPolicyDecision = newPolicyDecision
        }

        // When no UI surface (Popover/Dashboard) is visible, skip expensive Observable chart/diagnostics churn!
        guard activeVisibleSurfaces > 0 else {
            return
        }

        interfaceSummaries = summaries
        if activeScopeRxBytes != activeTotals.rx { activeScopeRxBytes = activeTotals.rx }
        if activeScopeTxBytes != activeTotals.tx { activeScopeTxBytes = activeTotals.tx }
        if unclassifiedTotalBytes != newUnclass { unclassifiedTotalBytes = newUnclass }
        let crossDayBytes = crossDay.rx.addingReportingOverflow(crossDay.tx)
        let crossDayTotal = crossDayBytes.overflow ? UInt64.max : crossDayBytes.partialValue
        if crossDayUnassignedBytes != crossDayTotal { crossDayUnassignedBytes = crossDayTotal }
        if physicalRxBytes != combinedAllScopes.rx { physicalRxBytes = combinedAllScopes.rx }
        if physicalTxBytes != combinedAllScopes.tx { physicalTxBytes = combinedAllScopes.tx }
        if liveRateSnapshot != liveRates { liveRateSnapshot = liveRates }

        // Publish timestamped points only while a native surface is visible.
        let points = liveTrend.recordedPoints
        if liveTrendPoints != points { liveTrendPoints = points }

        if reconciledQuota != reconciled {
            reconciledQuota = reconciled
        }

        if let remDl = reconciled.download.conservativeRemainingBytes,
           let localHorizon = tracker.secondsUntilLocalDayEnds(after: now) {
            let rawForecast = TrafficPredictor.forecastTimeToQuota(
                remainingBytes: remDl, samples: throughputHistory.samples, secondsUntilLocalDayEnds: localHorizon
            )
            // M2: Downgrade forecast confidence when local counters are stale lower-bound estimates
            if reconciled.download.isLowerBoundEstimate && (rawForecast.confidence == .high || rawForecast.confidence == .medium) {
                forecast = ForecastResult(
                    estimatedSecondsToQuota: rawForecast.estimatedSecondsToQuota,
                    meanBytesPerSecond: rawForecast.meanBytesPerSecond,
                    confidence: .low,
                    reason: "\(rawForecast.reason) (lower-bound stale local counter)",
                    limit: rawForecast.limit
                )
            } else {
                forecast = rawForecast
            }
        } else {
            forecast = ForecastResult(estimatedSecondsToQuota: nil, meanBytesPerSecond: nil, confidence: .unknown, reason: "配額或本機帳本時窗未知")
        }
        anomaly = TrafficPredictor.detectSpikeAnomaly(
            currentBytesPerSecond: measuredScopeRxRate,
            baselineSamples: Array(throughputHistory.samples.dropLast())
        )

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
            safeModeActive: isInSafeMode || hasPendingRecoverySnapshot,
            providerFreshness: reconciled.providerFreshness,
            at: now
        )
        lastUpdatedAt = now
    }

    public func loadHistoryAndRefreshProviders() async {
        guard !isPreparingForTermination else { return }
        await checkpointLedger(immediate: true)
        await checkCrashRecoveryOnStartup()
        await probeNetworkQualityAndIdentity(includePing: activeVisibleSurfaces > 0)
        await reloadSQLiteHistory()
        await refreshCampusProviders(manual: false)
        await evaluatePowerAndWorkflows()
    }

    /// Migrates legacy `~/.nchu_traffic_state.json` into SQLite monotonically via `LegacyTrafficState` (R4.1).
    public func migrateLegacyStateIfPresent(force: Bool = false) async {
        guard !isPreparingForTermination else { return }
        _ = try? await historyMaintenance.perform(.importLegacy, work: {
            await performLegacyMigration(force: force)
        })
    }

    private func performLegacyMigration(force: Bool) async {
        guard let store else {
            if force {
                statusBannerIsError = true
                statusBannerMessage = t("SQLite 資料庫未就緒，無法匯入舊版資料。", "SQLite store unavailable; cannot migrate legacy data.")
            }
            return
        }
        if !force {
            do {
                let previouslySuppressed = UserDefaults.standard.bool(forKey: "netguard_legacy_migration_suppressed")
                guard try await store.canAutomaticallyImportLegacyState(previouslySuppressed: previouslySuppressed) else { return }
            } catch {
                legacyMigrationStatus = t(
                    "無法確認匯入設定，已略過自動匯入舊版紀錄。",
                    "Could not verify the import setting. Automatic legacy import was skipped."
                )
                return
            }
        }
        let legacyData: Data? = await Task.detached(priority: .utility) {
            let legacyURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".nchu_traffic_state.json")
            guard FileManager.default.fileExists(atPath: legacyURL.path) else { return nil }
            return try? Data(contentsOf: legacyURL)
        }.value

        guard let legacyData else {
            if force {
                legacyMigrationStatus = t("未找到 ~/.nchu_traffic_state.json", "No ~/.nchu_traffic_state.json found")
                statusBannerIsError = false
                statusBannerMessage = t("本機未發現舊版 v3.x 狀態檔（~/.nchu_traffic_state.json）。", "No legacy v3.x state file found at ~/.nchu_traffic_state.json.")
            }
            return
        }

        do {
            let legacy = try JSONDecoder().decode(LegacyTrafficState.self, from: legacyData)
            let alreadyMigratedDate = UserDefaults.standard.string(forKey: "netguard_legacy_migrated_date")
            if !force && alreadyMigratedDate == legacy.date {
                return
            }

            let snapshots = legacy.toSnapshots(capturedAt: Date(), monotonicSeconds: ProcessInfo.processInfo.systemUptime)
            let scopeMapping: [(scope: String, snap: TrafficSnapshot)] = [
                (QuotaScope.dormWired.rawValue, snapshots[0]),
                (QuotaScope.campusWifi.rawValue, snapshots[1]),
                (QuotaScope.externalUnmetered.rawValue, snapshots[2])
            ]

            let rows = scopeMapping.filter { $0.snap.rxBytes > 0 || $0.snap.txBytes > 0 }.map { item in
                DailyTrafficRow(dateKey: legacy.date, scope: item.scope,
                                rxBytes: item.snap.rxBytes, txBytes: item.snap.txBytes)
            }
            try await store.upsertDailyMonotonicBatch(rows)
            let importedScopes = rows.count

            // An explicit import does not restore the permission for future automatic imports.
            UserDefaults.standard.set(legacy.date, forKey: "netguard_legacy_migrated_date")
            let summary = t(
                "已從舊版狀態檔遷移 \(legacy.date)（\(importedScopes) 個分類）",
                "Migrated legacy state for \(legacy.date) (\(importedScopes) scope(s))"
            )
            legacyMigrationStatus = summary
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .traffic,
                    reason: "Migrated legacy ~/.nchu_traffic_state.json (\(legacy.date), \(importedScopes) scopes)",
                    outcome: .succeeded
                )
            )
            if force {
                statusBannerIsError = false
                statusBannerMessage = summary
                await reloadSQLiteHistory()
            }
        } catch {
            if force {
                statusBannerIsError = true
                statusBannerMessage = t(
                    "舊版狀態檔解析失敗：\(error.localizedDescription)",
                    "Failed to migrate legacy state file: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Prunes SQLite rows older than `retentionDays` and trims audit log to bounded retention (R4.5).
    public func applyRetentionPolicyNow() async {
        guard !isPreparingForTermination else { return }
        _ = try? await historyMaintenance.perform(.pruneHistory, work: {
            await performRetentionCleanup()
        })
    }

    private func performRetentionCleanup() async {
        guard let store else {
            statusBannerIsError = true
            statusBannerMessage = t("SQLite 資料庫尚未初始化。", "SQLite store unavailable.")
            return
        }
        guard let cutoffDate = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let cutoffKey = formatter.string(from: cutoffDate)
        do {
            try await store.applyRetentionPolicy(cutoffDateKey: cutoffKey)
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .traffic,
                    reason: "Pruned SQLite traffic records older than \(cutoffKey) (\(retentionDays)d retention)",
                    outcome: .succeeded
                )
            )
            await reloadSQLiteHistory()
            statusBannerIsError = false
            statusBannerMessage = t(
                "已完成資料保留清理（移除 \(cutoffKey) 以前的舊紀錄）。",
                "Retention cleanup complete (pruned records before \(cutoffKey))."
            )
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t(
                "清理逾期資料失敗：\(error.localizedDescription)",
                "Failed to prune expired data: \(error.localizedDescription)"
            )
        }
    }

    /// Clears the SQLite ledger first. No live or unsaved state is reset if that transaction fails.
    public func deleteAllLocalDataNow() async {
        guard !isPreparingForTermination else { return }
        guard let store else {
            statusBannerIsError = true
            statusBannerMessage = t("SQLite 資料庫尚未初始化。", "SQLite store unavailable.")
            return
        }
        do {
            try await historyMaintenance.perform(.eraseHistory, work: {
                try await store.deleteAllData()
            }, committed: {
                finishLocalHistoryErase()
            })
        } catch LocalHistoryMaintenanceError.pendingWrites {
            statusBannerIsError = true
            statusBannerMessage = t("仍有本機資料正在儲存，未執行清除。請稍後重試。", "Local writes are still in progress. Nothing was erased; try again shortly.")
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t(
                "清除本機資料失敗：\(error.localizedDescription)",
                "Failed to delete local data: \(error.localizedDescription)"
            )
        }
    }

    private func finishLocalHistoryErase() {
        storageGeneration &+= 1
        tracker.resetAll()
        counterDayBoundary.reset()
        eligibleQuotaNotices.removeAll()
        acceptedQuotaTiersThisSession.removeAll()
        crossDayUnassignedBytes = 0
        eventLog.removeAll()
        scopedLedger = ScopedDailyLedger()
        lastObservedTrackerTotals.removeAll()
        activeScopeRxBytes = 0
        activeScopeTxBytes = 0
        physicalRxBytes = 0
        physicalTxBytes = 0
        unclassifiedTotalBytes = 0
        interfaceSummaries = []
        throughputHistory.removeAll()
        reconciledQuota = nil
        forecast = nil
        anomaly = nil
        menuBarTitle = "—"
        resetLiveTrafficTrend()
        trafficHistory = .loaded(DailyTrafficHistory(
            dateKeys: tracker.recentDateKeys(endingAt: Date(), limitDays: 14), rows: []
        ))
        // Keep the preference for older builds; the current SQLite erase already committed its durable marker.
        UserDefaults.standard.set(true, forKey: "netguard_legacy_migration_suppressed")
        legacyMigrationStatus = nil
        ledgerPersistenceIssue = nil
        statusBannerIsError = false
        statusBannerMessage = t("已清除所有本機 SQLite 流量與稽核紀錄。", "Deleted all local SQLite traffic history and audit logs.")
    }

    /// Queries NCHU Top 1000 & IP Blocklist when on campus IP (140.120.*) or explicitly requested (saves idle TLS overhead off-campus).
    /// Binds request-time `(ip, scope, dateKey)` BEFORE awaiting and discards stale responses if the network/day changed in-flight.
    public func refreshCampusProviders(manual: Bool = true) async {
        let reqIP = localIPv4
        let detectedScope = detectedProfileChoice.quotaProfile.scope
        let reqScope = detectedScope.rawValue
        let reqGeneration = scopeAttribution.generation
        let reqDateKey = tracker.dateKey(for: Date())

        if reqIP.hasPrefix("140.120."), detectedScope == .dormWired || detectedScope == .campusWifi {
            let result = await campusProvider.fetchTop1000(targetIP: reqIP)
            let nowDateKey = tracker.dateKey(for: Date())
            // Discard stale response if network IP, scope, or local day changed while request was in-flight
            guard localIPv4 == reqIP,
                  detectedProfileChoice.quotaProfile.scope.rawValue == reqScope,
                  scopeAttribution.generation == reqGeneration,
                  nowDateKey == reqDateKey else {
                return
            }
            providerObservation = result.observation
            providerObservationScope = reqScope
            providerObservationIP = reqIP
            providerObservationDateKey = reqDateKey
            await refreshCampusBlocklist()
            refreshNow()
        } else {
            providerObservation = nil
            providerObservationScope = nil
            providerObservationIP = nil
            providerObservationDateKey = nil
            if manual {
                await refreshCampusBlocklist()
                refreshNow()
            }
        }
    }

    private func invalidateDetectedScopes() {
        eligibleQuotaNotices.removeAll()
        wifiLinkEvidence.clear()
        scopeAttribution.invalidate()
        classificationConfidence = .unknown
        policyScopeFreshness = .unknown
        latestPolicyDecision = nil
        throughputHistory.removeAll()
        reconciledQuota = nil
        forecast = nil
        anomaly = nil
        clearCampusObservations()
        applyDetectedLedger(.unclassified)
        refreshNow()
    }

    private func invalidateWiFiAssociation(_ interface: String, refresh: Bool = true) {
        let revokedScope = scopeAttribution.scope(for: interface)
        eligibleQuotaNotices.removeAll { $0.scope == revokedScope }
        wifiLinkEvidence.clear()
        scopeAttribution.invalidate(interface: interface)
        if primaryInterfaceName == interface {
            classificationConfidence = .unknown
            policyScopeFreshness = .unknown
            latestPolicyDecision = nil
            applyDetectedLedger(.unclassified)
            clearCampusObservations()
        }
        if primaryInterfaceName == interface || selectedProfileChoice == .nchuCampusWifi {
            throughputHistory.removeAll()
            reconciledQuota = nil
            forecast = nil
            anomaly = nil
        }
        if refresh { refreshNow() }
    }

    /// Only the user's explicit UI action creates the location authorization adapter.
    public func requestWiFiIdentityAccess() {
        if wifiIdentityPermission == nil {
            wifiIdentityPermission = WiFiIdentityPermission { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch status {
                    case .pending:
                        self.wifiIdentityPermissionMessage = self.t("請在 macOS 對話框選擇是否允許。", "Choose whether to allow access in the macOS dialog.")
                    case .allowed:
                        self.wifiPermissionAllowsEvidence = true
                        self.wifiIdentityPermissionMessage = self.t("已允許辨識，正在重新確認連線。", "Wi-Fi identification allowed; checking the association again.")
                        self.wifiAssociationChanged(self.discoveredWifiDevice)
                    case .denied:
                        self.wifiPermissionAllowsEvidence = false
                        self.wifiIdentityPermissionMessage = self.t("未開啟辨識權限。可在系統設定的定位服務調整；資料不足時仍記為未分類。", "Wi-Fi identification is off. You can change Location Services in System Settings; traffic remains unclassified when evidence is unavailable.")
                        self.wifiAssociationChanged(self.discoveredWifiDevice)
                    }
                }
            }
        }
        wifiIdentityPermission?.request()
    }

    private func wifiAssociationChanged(_ changedInterface: String?) {
        if let interface = changedInterface ?? discoveredWifiDevice {
            invalidateWiFiAssociation(interface)
        } else {
            invalidateDetectedScopes()
        }
        // One association may emit separate link, SSID and BSSID events.
        pendingWiFiRefresh?.cancel()
        pendingWiFiRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self else { return }
            await self.probeNetworkQualityAndIdentity(includePing: false)
        }
    }

    private func checkWiFiIdentityOnly() async {
        guard !checkingWiFiIdentity, let wifi = discoveredWifiDevice else { return }
        checkingWiFiIdentity = true
        defer { checkingWiFiIdentity = false }
        let generation = scopeAttribution.generation
        let identifier = await WiFiLinkMonitor.identifier(for: wifi)
        guard generation == scopeAttribution.generation, discoveredWifiDevice == wifi else { return }
        let wasClassified = scopeAttribution.scope(for: wifi) != .unclassified
        if wasClassified && wifiLinkEvidence.renew(
            matching: identifier, at: ProcessInfo.processInfo.systemUptime, maxAge: Self.wifiEvidenceLifetimeSeconds
        ) { return }
        if wasClassified { invalidateWiFiAssociation(wifi) }
        if identifier != nil { await probeNetworkQualityAndIdentity(includePing: false) }
    }

    private func clearCampusObservations() {
        providerObservation = nil
        providerObservationScope = nil
        providerObservationIP = nil
        providerObservationDateKey = nil
        blockStatus = nil
        blockStatusIP = nil
        blockStatusDateKey = nil
    }

    private func loadAuditHistoryFromSQLite() async {
        guard let store else { return }
        let generation = storageGeneration

        // A6: Isolate audit log loading so a single corrupt audit row never blocks today's traffic ledger restoration
        do {
            let recentEvents = try await store.fetchRecentAuditEvents(limit: 50)
            guard generation == storageGeneration, !isDeletingAllData else { return }
            if !recentEvents.isEmpty {
                let existingIDs = Set(eventLog.map(\.id))
                let merged = recentEvents.filter { !existingIDs.contains($0.id) }
                eventLog.append(contentsOf: merged)
                eventLog.sort { $0.timestamp > $1.timestamp }
                if eventLog.count > maxEventLogSize {
                    eventLog.removeLast(eventLog.count - maxEventLogSize)
                }
            }
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t(
                "讀取稽核事件紀錄失敗：\(error.localizedDescription)",
                "Failed to load audit events: \(error.localizedDescription)"
            )
        }
    }

    private func appendEvent(_ event: EventRecord) {
        guard !isDeletingAllData else { return }
        eventLog.insert(event, at: 0)
        if eventLog.count > maxEventLogSize {
            eventLog.removeLast(eventLog.count - maxEventLogSize)
        }
        if let store, historyMaintenance.beginWrite() {
            let generation = storageGeneration
            Task {
                defer { historyMaintenance.endWrite() }
                do {
                    try await store.appendAuditEvent(event)
                } catch {
                    guard storageGeneration == generation, !isDeletingAllData else { return }
                    statusBannerIsError = true
                    statusBannerMessage = t(
                        "寫入稽核事件失敗：\(error.localizedDescription)",
                        "Failed to persist audit event: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    /// Probes default interface, IPv4, gateway, DNS, and (when UI is visible) Ping/Jitter/Loss using timeout-bounded subprocesses (C2).
    public func probeNetworkQualityAndIdentity(includePing: Bool = true) async {
        let observation = scopeAttribution.beginProbe()
        func runBounded(_ path: String, _ args: [String], timeout: TimeInterval = 5.0) async -> String {
            guard let result = try? await BoundedSubprocess.run(path, arguments: args, timeoutSeconds: timeout),
                  result.exitCode == 0 else { return "" }
            return result.stdout
        }

        if discoveredWifiDevice == nil {
            discoveredWifiDevice = try? await networkAdapter.discoverWiFiDeviceName()
        }
        let wifiDev = discoveredWifiDevice
        let wifiBefore: String?
        if let wifiDev { wifiBefore = await WiFiLinkMonitor.identifier(for: wifiDev) }
        else { wifiBefore = nil }

        // 1. Default route -> interface & gateway
        let routeOut = await runBounded("/sbin/route", ["-n", "get", "default"], timeout: 4.0)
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

        // 2. Read the default interface's IPv4.
        var ip = "—"
        if iface != "—" {
            let ipOut = await runBounded("/usr/sbin/ipconfig", ["getifaddr", iface], timeout: 3.0)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !ipOut.isEmpty { ip = ipOut }
        }

        // 3. DNS servers & search domains from /etc/resolv.conf (read off MainActor per N1)
        let resolvInfo: (servers: [String], domains: [String]) = await Task.detached(priority: .utility) {
            var servers: [String] = []
            var domains: [String] = []
            if let resolv = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
                for line in resolv.components(separatedBy: .newlines) {
                    let t = line.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("nameserver ") {
                        let addr = t.replacingOccurrences(of: "nameserver ", with: "").trimmingCharacters(in: .whitespaces)
                        if !addr.isEmpty && !servers.contains(addr) {
                            servers.append(addr)
                        }
                    } else if t.hasPrefix("search ") || t.hasPrefix("domain ") {
                        let parts = t.split(separator: " ").dropFirst().map(String.init)
                        for d in parts where !d.isEmpty && !domains.contains(d) {
                            domains.append(d)
                        }
                    }
                }
            }
            return (servers, domains)
        }.value
        let dnsList = resolvInfo.servers
        let dnsDomains = resolvInfo.domains

        // Optional Wi-Fi SSID (gracefully nil if macOS redacts or Wi-Fi is off)
        let wifiSSID: String? = await {
            guard let wifiDev else { return nil }
            let out = await runBounded("/usr/sbin/networksetup", ["-getairportnetwork", wifiDev], timeout: 2.5)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("Current Wi-Fi Network:") {
                let name = out.replacingOccurrences(of: "Current Wi-Fi Network:", with: "").trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : name
            }
            return nil
        }()

        // 4. Bounded Ping probe (only when UI is visible or explicitly requested to keep idle CPU near 0%)
        func probePing(target: String) async -> PingMetrics {
            let pingOut = await runBounded("/sbin/ping", ["-c", "3", "-i", "0.2", "-W", "1000", target], timeout: 5.0)
            return PingOutputParser.parse(pingOut)
        }

        var pingRes = PingMetrics(averageLatencyMs: pingLatencyMs, jitterMs: pingJitterMs, packetLossPercent: packetLossPercent)
        if includePing {
            pingRes = await probePing(target: "1.1.1.1")
            if pingRes.averageLatencyMs == nil && gw != "—" {
                pingRes = await probePing(target: gw)
            }
        }

        let info = (iface: iface, ip: ip, gw: gw, dns: dnsList, ping: pingRes.averageLatencyMs, jitter: pingRes.jitterMs, loss: pingRes.packetLossPercent)

        // R5: Evidence-based primary interface classification (confirmed vs inferred)
        let primaryClassification = wifiDev == nil
            ? NetworkClassificationResult(scope: .unclassified, confidence: .unknown, reason: "Wi-Fi device not identified")
            : NetworkClassifier.classify(InterfaceIdentityInput(
                interfaceName: info.iface,
                isWifiInterface: info.iface == wifiDev,
                ipv4: info.ip == "—" ? nil : info.ip,
                gateway: info.gw == "—" ? nil : info.gw,
                dnsServers: dnsList,
                dnsSearchDomains: dnsDomains,
                wifiSSID: info.iface == wifiDev ? wifiSSID : nil
            ))
        // Independently classify active secondary physical NICs using tracker.summaries() (always populated even when UI is hidden!)
        // and pass empty DNS lists so primary interface's /etc/resolv.conf never leaks onto a secondary interface.
        guard observation == scopeAttribution.generation else { return }
        var nextScopeMap: [String: QuotaScope] = [:]
        if InterfaceClassifier.classify(info.iface).isCountedInPhysicalTotal {
            nextScopeMap[info.iface] = primaryClassification.scope
        }
        let secondaryPhysicals = tracker.summaries().values
            .filter { wifiDev != nil && $0.kind.isCountedInPhysicalTotal && $0.interfaceName != info.iface }
            .map(\.interfaceName)
        for secName in secondaryPhysicals {
            let secIP = await runBounded("/usr/sbin/ipconfig", ["getifaddr", secName], timeout: 2.0)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secIP.isEmpty else { continue }
            let secIsWifi = (secName == wifiDev)
            let secResult = NetworkClassifier.classify(
                InterfaceIdentityInput(
                    interfaceName: secName,
                    isWifiInterface: secIsWifi,
                    ipv4: secIP,
                    gateway: nil,
                    dnsServers: [],
                    dnsSearchDomains: [],
                    wifiSSID: secIsWifi ? wifiSSID : nil
                )
            )
            if secResult.scope != .unclassified {
                nextScopeMap[secName] = secResult.scope
            }
        }
        if let wifiDev {
            let wifiAfter = await WiFiLinkMonitor.identifier(for: wifiDev)
            guard observation == scopeAttribution.generation else { return }
            if wifiLinkEvidence.bind(before: wifiBefore, after: wifiAfter, at: ProcessInfo.processInfo.systemUptime) {
                if wifiPermissionAllowsEvidence {
                    wifiIdentityPermissionMessage = t("已取得目前 Wi-Fi 的本機辨識資料。", "Local Wi-Fi identity is available for this association.")
                }
            } else {
                nextScopeMap.removeValue(forKey: wifiDev)
                if wifiPermissionAllowsEvidence {
                    wifiIdentityPermissionMessage = t("系統尚未提供基地台身分；目前 Wi-Fi 流量暫記未分類。", "Access-point identity is unavailable; Wi-Fi traffic is temporarily unclassified.")
                }
            }
        }
        guard scopeAttribution.publish(nextScopeMap, for: observation) else { return }
        let identityChanged = primaryInterfaceName != info.iface || localIPv4 != info.ip || defaultGateway != info.gw
        if identityChanged {
            scopeAttribution.clearIntervalBaseline()
            clearCampusObservations()
            policyScopeFreshness = .unknown
            latestPolicyDecision = nil
            throughputHistory.removeAll()
            if !includePing {
                pingLatencyMs = nil
                pingJitterMs = nil
                packetLossPercent = nil
                linkQualityScore = nil
                lastPingAt = nil
            }
        }
        primaryInterfaceName = info.iface
        localIPv4 = info.ip
        defaultGateway = info.gw
        dnsServers = info.dns
        classificationConfidence = nextScopeMap[info.iface] == nil ? .unknown : primaryClassification.confidence
        switch scopeAttribution.scope(for: info.iface) {
        case .dormWired: applyDetectedLedger(.nchuDormWired)
        case .campusWifi: applyDetectedLedger(.nchuCampusWifi)
        case .externalUnmetered: applyDetectedLedger(.externalUnmetered)
        case .unclassified: applyDetectedLedger(.unclassified)
        }

        if includePing {
            lastPingAt = Date()
            pingLatencyMs = info.ping
            pingJitterMs = info.jitter
            packetLossPercent = info.loss
            let probeSample = LinkProbeSample(
                interfaceName: info.iface, reachable: info.ping != nil, latencyMs: info.ping,
                packetLossRatio: (info.loss ?? 100.0) / 100.0, probeBytesUsed: 192, sampledAt: Date()
            )
            linkQualityScore = qualityEvaluator.score(probeSample)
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
            let (data, response) = try await getSpeedTestSession().data(for: req)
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
        let reqIP = localIPv4
        let generation = scopeAttribution.generation
        let ipArg = reqIP == "—" ? nil : reqIP
        let reqDateKey = tracker.dateKey(for: Date())
        let status = await campusProvider.fetchBlocklist(targetIP: ipArg)
        let nowDateKey = tracker.dateKey(for: Date())
        // Discard stale blocklist result if IP or day changed while request was in-flight
        guard localIPv4 == reqIP, scopeAttribution.generation == generation, nowDateKey == reqDateKey else {
            return
        }
        blockStatus = status
        blockStatusIP = reqIP
        blockStatusDateKey = reqDateKey
        let currentlyBlocked = status.freshness == .fresh && status.isBlocked
        appendEvent(
            EventRecord(
                id: UUID().uuidString,
                timestamp: Date(),
                category: .security,
                reason: "Campus blocklist check: \(status.freshness.rawValue)\(currentlyBlocked ? " (BLOCKED)" : "")",
                outcome: status.freshness == .fresh ? .succeeded : .unknown
            )
        )
    }

    public func sampleAppTraffic() async {
        guard let output = try? await BoundedSubprocess.run(
            "/usr/bin/nettop",
            arguments: ["-P", "-L", "1", "-J", "bytes_in,bytes_out"],
            timeoutSeconds: 8.0
        ), output.exitCode == 0, !output.stdout.isEmpty else {
            return
        }
        // R3: nettop -L 1 reports per-process lifetime bytes since launch, not daily bytes; pass nil for physicalTotalBytes
        appTrafficSummary = AppTrafficAggregator.aggregate(nettopCSV: output.stdout, physicalTotalBytes: nil)
    }

    public func copyCSVToClipboard() async {
        guard let store else {
            statusBannerIsError = true
            statusBannerMessage = t("SQLite 資料庫尚未初始化，無法匯出 CSV。", "SQLite database unavailable; cannot export CSV.")
            return
        }
        let generation = storageGeneration
        let keys = tracker.recentDateKeys(endingAt: Date(), limitDays: 365)
        guard !isDeletingAllData, let start = keys.first, let end = keys.last else { return }
        do {
            let csv = try await store.exportDailyCSV(in: start...end)
            guard generation == storageGeneration, !isDeletingAllData else { return }
            guard let csv else {
                statusBannerIsError = false
                statusBannerMessage = t("近 365 日沒有可匯出的流量紀錄，未更動剪貼簿。", "No traffic rows in the last 365 days. The clipboard was not changed.")
                return
            }
            NSPasteboard.general.clearContents()
            let copied = NSPasteboard.general.setString(csv, forType: .string)
            statusBannerIsError = !copied
            statusBannerMessage = copied
                ? t("已複製近 365 個日曆日內的流量紀錄。", "Copied saved traffic rows from the last 365 calendar days.")
                : t("無法將流量 CSV 寫入剪貼簿。", "Could not write the traffic CSV to the clipboard.")
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t(
                "匯出 CSV 失敗：\(error.localizedDescription)",
                "Failed to export CSV: \(error.localizedDescription)"
            )
        }
    }

    public func copyRedactedDiagnosticsToClipboard() {
        guard let report = diagnosticsReport else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(report)
            guard let raw = String(data: data, encoding: .utf8) else {
                statusBannerIsError = true
                statusBannerMessage = t("診斷報告編碼失敗。", "Failed to decode diagnostics UTF-8 output.")
                return
            }
            let safe = DiagnosticsEngine.redactSensitiveText(raw)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(safe, forType: .string)
            statusBannerIsError = false
            statusBannerMessage = t("已複製去識別化診斷報告 JSON 至剪貼簿。", "Copied redacted diagnostics JSON to clipboard.")
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t("診斷報告序列化失敗：\(error.localizedDescription)", "Failed to encode diagnostics JSON: \(error.localizedDescription)")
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
        let optInIDs = protectedWorkflows.filter(\.optIn).map(\.id)
        UserDefaults.standard.set(optInIDs, forKey: "netguard_optin_workflow_ids")
        Task { await evaluatePowerAndWorkflows() }
    }

    // MARK: - R5.0 Automation, Workflow, Power & Transactional Recovery Wiring

    private func buildActivePolicyRules() -> [PolicyRule] {
        [
            PolicyRule(
                id: "quota-warn-70",
                name: "Quota Warning (70%)",
                priority: 10,
                enabled: true,
                minQuotaUsageRatio: 0.70,
                actionKind: .notifyOnly,
                requiresAuthorization: false,
                isMandatory: false
            ),
            PolicyRule(
                id: "quota-failover-95",
                name: "Auto Wi-Fi Failover (95%)",
                priority: 100,
                enabled: autoFailoverEnabled,
                minQuotaUsageRatio: 0.95,
                actionKind: .reorderServices,
                requiresAuthorization: true,
                isMandatory: false
            )
        ]
    }

    /// Checks for any unfinished transactional recovery snapshot left from a prior crash.
    public func checkCrashRecoveryOnStartup() async {
        do {
            if let pending = try await recoveryCoordinator.checkForCrashRecovery() {
                isInSafeMode = await recoveryCoordinator.isInSafeMode
                hasPendingRecoverySnapshot = true
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .recovery,
                    reason: "Detected pending recovery snapshot \(pending.transactionID); Safe Mode engaged",
                    outcome: .unknown,
                    metadata: ["transactionID": pending.transactionID]
                )
                appendEvent(evt)
                statusBannerIsError = true
                statusBannerMessage = t(
                    "偵測到未完成的網路交易快照，已進入 Safe Mode。請至「診斷與復原」執行復原。",
                    "Detected an unfinished network transaction snapshot; Safe Mode is active. Open Diagnostics to recover."
                )
            } else {
                isInSafeMode = await recoveryCoordinator.isInSafeMode
            }
        } catch {
            isInSafeMode = true
            statusBannerIsError = true
            statusBannerMessage = t(
                "讀取復原快照失敗（可能格式損毀），已保守進入 Safe Mode：\(error.localizedDescription)",
                "Failed to read recovery snapshot (possibly corrupted); engaged Safe Mode: \(error.localizedDescription)"
            )
        }
    }

    /// Explicitly rolls back a pending recovery snapshot via `TransactionalRecoveryCoordinator`.
    public func recoverFromPendingSnapshotNow() async {
        guard !isRunningAutomationStep else { return }
        isRunningAutomationStep = true
        defer { isRunningAutomationStep = false }
        do {
            let result = try await recoveryCoordinator.recoverFromPendingSnapshot()
            isInSafeMode = await recoveryCoordinator.isInSafeMode
            // A7: Check real snapshot presence on disk via POSIX lstat (EACCES retains pending flag)
            let snapExists = await Task.detached(priority: .utility) {
                let snapPath = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".nchu_network_snapshot.json").path
                var st = stat()
                return (lstat(snapPath, &st) == 0) || (errno != ENOENT)
            }.value
            hasPendingRecoverySnapshot = snapExists
            appendEvent(result.event)
            statusBannerIsError = (result.outcome == .failed)
            statusBannerMessage = result.outcome == .rolledBack
                ? t("已從交易快照成功復原網路設定並解除 Safe Mode。", "Successfully recovered network state from snapshot and exited Safe Mode.")
                : t("快照復原結果：\(result.event.reason)", "Snapshot recovery result: \(result.event.reason)")
            refreshNow()
        } catch {
            isInSafeMode = true
            statusBannerIsError = true
            statusBannerMessage = t(
                "從快照復原失敗：\(error.localizedDescription)",
                "Failed to recover from snapshot: \(error.localizedDescription)"
            )
        }
    }

    /// Quarantines a corrupted recovery snapshot on disk and exits Safe Mode only if removal succeeds (N4).
    public func discardCorruptedSnapshotNow() async {
        guard !isRunningAutomationStep else { return }
        isRunningAutomationStep = true
        defer { isRunningAutomationStep = false }

        let outcome = await snapshotStore.quarantineCorruptedFile()
        switch outcome {
        case .failed(let detail):
            isInSafeMode = true
            hasPendingRecoverySnapshot = true
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .recovery,
                    reason: "Failed to quarantine corrupted recovery snapshot; Safe Mode retained: \(detail)",
                    outcome: .failed
                )
            )
            statusBannerIsError = true
            statusBannerMessage = t(
                "無法隔離或刪除損毀快照，已維持 Safe Mode：\(detail)",
                "Failed to quarantine or remove corrupted snapshot; Safe Mode retained: \(detail)"
            )
            refreshNow()
        case .quarantined(let backupPath):
            _ = await recoveryCoordinator.exitSafeModeManually()
            isInSafeMode = await recoveryCoordinator.isInSafeMode
            hasPendingRecoverySnapshot = false
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .recovery,
                    reason: backupPath != nil
                        ? "Quarantined corrupted recovery snapshot and cleared Safe Mode"
                        : "Removed corrupted recovery snapshot and cleared Safe Mode",
                    outcome: .observed
                )
            )
            statusBannerIsError = false
            statusBannerMessage = t("已隔離損毀快照並解除 Safe Mode。", "Quarantined corrupted snapshot and cleared Safe Mode.")
            refreshNow()
        case .missing:
            _ = await recoveryCoordinator.exitSafeModeManually()
            isInSafeMode = await recoveryCoordinator.isInSafeMode
            hasPendingRecoverySnapshot = false
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .recovery,
                    reason: "Cleared Safe Mode (no snapshot file on disk)",
                    outcome: .observed
                )
            )
            statusBannerIsError = false
            statusBannerMessage = t("磁碟無待處理快照，已解除 Safe Mode。", "No snapshot file found on disk; Safe Mode cleared.")
            refreshNow()
        }
    }

    /// Manually clears Safe Mode after user inspection.
    public func exitSafeModeManuallyNow() async {
        let cleared = await recoveryCoordinator.exitSafeModeManually()
        isInSafeMode = await recoveryCoordinator.isInSafeMode
        if cleared {
            appendEvent(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .recovery,
                    reason: "Safe Mode cleared manually by user",
                    outcome: .observed
                )
            )
            statusBannerIsError = false
            statusBannerMessage = t("已手動解除 Safe Mode。", "Safe Mode cleared manually.")
        } else {
            statusBannerIsError = true
            statusBannerMessage = t("目前有交易進行中，無法解除 Safe Mode。", "Cannot exit Safe Mode while a transaction is in flight.")
        }
        refreshNow()
    }

    /// Reads macOS lid state directly via IOKit (`IOPMrootDomain` -> `AppleClamshellState`) with zero subprocess overhead.
    private static func readClamshellClosedViaIOKit() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return false
        }
        return (prop as? Bool) ?? false
    }

    /// Evaluates active opt-in `ProtectedWorkflow` processes via `WorkflowDetector` and REAL macOS power/idle/audio signals via `PowerStateCoordinator` (A1/A2/A8).
    public func evaluatePowerAndWorkflows() async {
        let now = Date()
        let workflows = protectedWorkflows
        let hasOptInWorkflow = workflows.contains(where: { $0.isActive(at: now) })
        let match: WorkflowMatchResult
        if hasOptInWorkflow {
            // A8: Use full command-line args (`pid=,args=`) only when at least one workflow is opted-in
            let psOut = (try? await BoundedSubprocess.run("/bin/ps", arguments: ["-axo", "pid=,args="], timeoutSeconds: 4.0).stdout) ?? ""
            var processes: [ProcessDescriptor] = []
            for line in psOut.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                if parts.count == 2, let pid = Int32(parts[0]) {
                    let cmdLine = String(parts[1])
                    let firstToken = cmdLine.split(separator: " ").first.map(String.init) ?? cmdLine
                    let name = URL(fileURLWithPath: firstToken).lastPathComponent
                    processes.append(ProcessDescriptor(pid: pid, name: name, commandLine: cmdLine))
                }
            }
            match = WorkflowDetector.match(processes: processes, workflows: workflows, at: now)
        } else {
            match = WorkflowDetector.match(processes: [], workflows: workflows, at: now)
        }
        activeProtectedWorkflowNames = match.activeWorkflows.map(\.name)

        // A1: Read real macOS clamshell directly via IOKit (zero /usr/sbin/ioreg subprocess spawn),
        // HID idle via CoreGraphics, and audio assertion signals off MainActor
        let clamshellClosed = Self.readClamshellClosedViaIOKit()

        // N3: Check explicit power-assertion lines (PreventUserIdleSystemSleep / DisplaySleep) held by audio daemons
        let pmsetOut = (try? await BoundedSubprocess.run("/usr/bin/pmset", arguments: ["-g", "assertions"], timeoutSeconds: 3.0).stdout) ?? ""
        let audioActive = PowerStateCoordinator.isAudioAssertionActive(pmsetAssertionsOutput: pmsetOut)

        let idleSeconds: Double = {
            if let anyEvent = CGEventType(rawValue: ~0) {
                let raw = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
                return raw.isFinite && raw >= 0 ? raw : 0
            }
            return 0
        }()

        // N2: Use CoreGraphics CGDisplayIsBuiltin so clamshell desktop mode
        // (1 external display, built-in panel off) is accurately detected as hasExternalDisplay == true.
        let hasExternalDisplay: Bool = {
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            guard count > 0 else { return false }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetActiveDisplayList(count, &ids, &count)
            return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
        }()
        let env = PowerEnvironment(
            isClamshellClosed: clamshellClosed,
            hasExternalDisplay: hasExternalDisplay,
            isDisplayAsleep: isDisplayAsleep,
            isSystemAsleep: isSystemAsleep,
            idleSeconds: idleSeconds,
            isAudioActive: audioActive
        )
        let previousRec = latestPowerRecommendation
        let rec = PowerStateCoordinator.evaluate(
            environment: env,
            hasProtectedWorkflowActive: !match.activeWorkflows.isEmpty
        )
        latestPowerRecommendation = rec

        // A2: Real consumer for lidGuardEnabled — emits advisory audit event & banner on idle/sleep transition (never kills processes)
        if lidGuardEnabled && rec == .recommendPauseBackgroundTraffic {
            let cooldownElapsed = lastPowerAdvisoryAt.map { now.timeIntervalSince($0) >= 600.0 } ?? true
            if previousRec != .recommendPauseBackgroundTraffic || cooldownElapsed {
                lastPowerAdvisoryAt = now
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: now,
                    category: .policy,
                    reason: String(format: "Lid/Idle Guard advisory: recommend pausing background traffic (idle=%.0fs, clamshell=%@, audio=%@)", idleSeconds, clamshellClosed ? "closed" : "open", audioActive ? "active" : "idle"),
                    outcome: .observed
                )
                appendEvent(evt)
                statusBannerIsError = false
                statusBannerMessage = t(
                    "離座/闔蓋守護建議：偵測到系統長時間閒置且無音訊活動，建議暫停大型背景下載。",
                    "Lid/Idle Guard advisory: system appears unattended with no active audio; consider pausing background downloads."
                )
            }
        }
    }

    /// Executes an on-demand Dry-Run preview through `TransactionalRecoveryCoordinator` (never mutates OS state).
    public func runAutomationDryRunPreview() async {
        guard !isRunningAutomationStep else { return }
        isRunningAutomationStep = true
        defer { isRunningAutomationStep = false }

        await evaluatePowerAndWorkflows()
        let currentServices = (try? await networkAdapter.currentServiceOrder()) ?? []
        var targetOrder = currentServices
        if let wifiIdx = targetOrder.firstIndex(of: "Wi-Fi"), wifiIdx != 0 {
            let wifi = targetOrder.remove(at: wifiIdx)
            targetOrder.insert(wifi, at: 0)
        }
        let action = NetworkAction(
            id: UUID().uuidString,
            kind: .reorderServices,
            targetService: targetOrder.first ?? "Wi-Fi",
            preconditions: ["wifi_service_present"],
            postconditions: ["service_order_matches_target"]
        )
        let req = MutationRequest(
            action: action,
            targetOrder: targetOrder.isEmpty ? nil : targetOrder,
            authorized: false,
            dryRun: true
        )
        let result = await recoveryCoordinator.execute(req)
        isInSafeMode = await recoveryCoordinator.isInSafeMode
        appendEvent(result.event)
        lastAutomationSummary = result.event.reason
        statusBannerIsError = false
        statusBannerMessage = t(
            "策略預演完成（Dry-Run，未修改系統設定）：\(result.event.reason)",
            "Dry-run preview complete (no system changes): \(result.event.reason)"
        )
    }

    /// Invoked on periodic tick when `autoFailoverEnabled` is ON and `PolicyEvaluator` emits `.reorderServices`.
    /// Respects `dryRunOnly`, `automationAuthorized`, Safe Mode, and a 5-minute cooldown.
    public func evaluateAutomatedFailoverIfNeeded() async {
        guard autoFailoverEnabled,
              policyScopeFreshness == .fresh,
              !isInSafeMode,
              !isRunningAutomationStep,
              let decision = latestPolicyDecision,
              decision.actionKind == .reorderServices else {
            return
        }
        let generation = scopeAttribution.generation
        let now = Date()
        if let lastAttempt = lastAutoFailoverAttemptAt, now.timeIntervalSince(lastAttempt) < 300.0 {
            return
        }
        lastAutoFailoverAttemptAt = now
        isRunningAutomationStep = true
        defer { isRunningAutomationStep = false }

        do {
            let currentServices = try await networkAdapter.currentServiceOrder()
            guard let wifiIdx = currentServices.firstIndex(of: "Wi-Fi"), wifiIdx != 0 else {
                lastAutomationSummary = "Wi-Fi already primary or unavailable"
                return
            }
            var targetOrder = currentServices
            let wifi = targetOrder.remove(at: wifiIdx)
            targetOrder.insert(wifi, at: 0)

            // P1: Dynamically discover Wi-Fi BSD device and probe REAL reachability/latency — never fabricate en0/15ms
            guard let wifiDev = try await networkAdapter.discoverWiFiDeviceName() else {
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: now,
                    category: .network,
                    reason: "Skipped failover: could not discover Wi-Fi hardware device",
                    outcome: .deferred
                )
                appendEvent(evt)
                lastAutomationSummary = evt.reason
                return
            }

            let wifiIP = ((try? await BoundedSubprocess.run("/usr/sbin/ipconfig", arguments: ["getifaddr", wifiDev], timeoutSeconds: 3.0).stdout) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wifiIP.isEmpty else {
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: now,
                    category: .network,
                    reason: "Skipped failover: fallback Wi-Fi (\(wifiDev)) has no IPv4 address",
                    outcome: .deferred
                )
                appendEvent(evt)
                lastAutomationSummary = evt.reason
                return
            }

            let pingRes = try? await BoundedSubprocess.run(
                "/sbin/ping",
                arguments: ["-c", "3", "-i", "0.2", "-W", "1000", "-b", wifiDev, "1.1.1.1"],
                timeoutSeconds: 4.5
            )
            let metrics = PingOutputParser.parse(pingRes?.stdout ?? "")
            let fbEval = PingOutputParser.evaluateFallbackHealth(
                interfaceName: wifiDev,
                exitCode: pingRes?.exitCode ?? -1,
                metrics: metrics,
                evaluator: qualityEvaluator,
                sampledAt: now
            )
            guard fbEval.healthy else {
                let reasonStr = String(
                    format: "Skipped failover: fallback Wi-Fi (%@) quality insufficient (score=%d, latency=%@, loss=%.0f%%)",
                    wifiDev,
                    fbEval.score.score,
                    metrics.averageLatencyMs.map { String(format: "%.1fms", $0) } ?? "n/a",
                    metrics.packetLossPercent ?? 100.0
                )
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: now,
                    category: .network,
                    reason: reasonStr,
                    outcome: .deferred
                )
                appendEvent(evt)
                lastAutomationSummary = evt.reason
                return
            }

            let activeOptInWorkflows = protectedWorkflows.filter { wf in
                wf.isActive(at: now) && activeProtectedWorkflowNames.contains(wf.name)
            }
            if let wf = activeOptInWorkflows.first(where: { $0.allowDeferNonEssential }) {
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: now,
                    category: .network,
                    reason: "Deferred failover while protected workflow '\(wf.name)' is active",
                    outcome: .deferred
                )
                appendEvent(evt)
                lastAutomationSummary = evt.reason
                return
            }

            guard generation == scopeAttribution.generation, policyScopeFreshness == .fresh, autoFailoverEnabled else { return }
            let effectiveDryRun = dryRunOnly || !automationAuthorized
            let action = NetworkAction(
                id: decision.id,
                kind: .reorderServices,
                targetService: "Wi-Fi",
                preconditions: ["wifi_live_probe_reachable"],
                postconditions: ["service_order_matches_target"]
            )
            let req = MutationRequest(
                transactionID: decision.id,
                action: action,
                targetOrder: targetOrder,
                authorized: automationAuthorized && !dryRunOnly,
                dryRun: effectiveDryRun
            )
            let tx = await recoveryCoordinator.execute(req)
            isInSafeMode = await recoveryCoordinator.isInSafeMode
            appendEvent(tx.event)
            lastAutomationSummary = tx.event.reason
            statusBannerIsError = (tx.outcome == .failed || tx.enteredSafeMode)
            statusBannerMessage = tx.event.reason
        } catch {
            statusBannerIsError = true
            statusBannerMessage = t(
                "讀取網路服務順序失敗：\(error.localizedDescription)",
                "Failed to query network service order: \(error.localizedDescription)"
            )
        }
    }

    public func setQuotaNoticesEnabled(_ enabled: Bool) async {
        guard !quotaNoticePermissionPending else { return }
        if enabled {
            quotaNoticePermissionPending = true
            defer { quotaNoticePermissionPending = false }
            do {
                guard try await QuotaAlertCenter.requestPermission() else {
                    quotaNoticeStatus = t("未獲 macOS 通知允許，可在系統設定調整。", "macOS notification permission is off. You can change it in System Settings.")
                    return
                }
                quotaNoticesEnabled = true
                UserDefaults.standard.set(true, forKey: "netguard_enable_local_quota_notices")
                quotaNoticeStatus = nil
                lastQuotaNoticeCheckUptime = 0
                refreshNow()
            } catch {
                quotaNoticeStatus = t("無法確認通知權限。", "Could not confirm notification permission.")
            }
        } else {
            quotaNoticesEnabled = false
            UserDefaults.standard.set(false, forKey: "netguard_enable_local_quota_notices")
            eligibleQuotaNotices.removeAll()
            quotaNoticeStatus = nil
        }
    }

    /// Called only by the test-notification button. Does not inspect or alter the usage watermark.
    public func previewQuotaNotice() async {
        guard quotaNoticesEnabled, !quotaNoticePreviewPending, !isPreparingForTermination else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if let previous = lastQuotaNoticePreviewUptime, uptime - previous < 5 { return }
        lastQuotaNoticePreviewUptime = uptime
        quotaNoticePreviewPending = true
        defer { quotaNoticePreviewPending = false }
        guard await QuotaAlertCenter.allowsScheduling() else {
            quotaNoticeStatus = t("macOS 沒有允許通知，未排入測試通知。", "macOS notification permission is off; preview not scheduled.")
            return
        }
        guard quotaNoticesEnabled, !isPreparingForTermination else { return }
        do {
            try await QuotaAlertCenter.enqueue(
                id: "quota.v1.preview",
                title: t("NetGuard 測試通知", "NetGuard test notification"),
                body: t("這是你要求的預覽，不代表已達用量門檻。", "Requested preview only; it does not indicate that a quota threshold was reached.")
            )
            quotaNoticeStatus = t(
                "macOS 已接受測試通知。如果沒看到橫幅，請檢查通知樣式或專注模式。",
                "macOS accepted the preview. If no banner appears, check notification style and Focus."
            )
        } catch {
            quotaNoticeStatus = t("無法排入測試通知。", "Could not schedule the test notification.")
        }
    }

    private func quotaCandidateStillApplies(_ candidate: QuotaNotificationCandidate, generation: UInt64) -> Bool {
        quotaNoticesEnabled && !isDeletingAllData && !isPreparingForTermination &&
            generation == storageGeneration &&
            candidate.dayKey == tracker.dateKey(for: Date()) &&
            eligibleQuotaNotices.contains(where: { $0.laneID == candidate.laneID && $0.percent >= candidate.percent })
    }

    private func deliverQuotaNotices() async {
        guard !deliveringQuotaNotices, quotaNoticesEnabled, !isPreparingForTermination, !isDeletingAllData, let store else { return }
        let candidates = eligibleQuotaNotices.filter { $0.isNew(after: acceptedQuotaTiersThisSession[$0.laneID] ?? 0) }
        guard !candidates.isEmpty else { return }
        deliveringQuotaNotices = true
        defer { deliveringQuotaNotices = false }
        let generation = storageGeneration
        guard await QuotaAlertCenter.allowsScheduling() else {
            quotaNoticeStatus = t("macOS 未允許用量提醒，目前未送出。", "macOS is not allowing quota alerts; no alert was scheduled.")
            return
        }
        let existing = await QuotaAlertCenter.existingRequestIDs()
        for candidate in candidates where quotaCandidateStillApplies(candidate, generation: generation) {
            do {
                let persisted = try await store.acceptedQuotaNotificationLevel(for: candidate)
                guard quotaCandidateStillApplies(candidate, generation: generation) else { continue }
                let recovered = QuotaNotificationPlanner.tiers.first {
                    existing.contains("\(candidate.laneID).\($0)")
                } ?? 0
                let accepted = max(persisted, recovered)
                if accepted > 0 { acceptedQuotaTiersThisSession[candidate.laneID] = accepted }
                if recovered > persisted {
                    try await saveQuotaNotice(store, candidate: candidate, level: recovered)
                }
                guard candidate.isNew(after: accepted), quotaCandidateStillApplies(candidate, generation: generation) else { continue }
                let scope = candidate.scope == .dormWired ? t("有線宿網", "Wired dorm") : t("校園 Wi-Fi", "Campus Wi-Fi")
                let direction = candidate.direction == .download ? t("下載", "download") : t("上傳", "upload")
                try await QuotaAlertCenter.enqueue(
                    id: candidate.requestID,
                    title: t("本機用量提醒", "Local usage alert"),
                    body: t(
                        "\(scope)\(direction)已記錄用量達參考門檻的 \(candidate.percent)%。並非校方帳單。",
                        "\(scope) \(direction) reached \(candidate.percent)% of the local reminder threshold. Not a campus billing measurement."
                    )
                )
                guard storageGeneration == generation, !isDeletingAllData else { continue }
                acceptedQuotaTiersThisSession[candidate.laneID] = candidate.percent
                // Record OS acceptance, not a banner/display claim.
                try await saveQuotaNotice(store, candidate: candidate)
                if generation == storageGeneration, !isDeletingAllData { quotaNoticeStatus = nil }
            } catch {
                if generation == storageGeneration, !isDeletingAllData {
                    quotaNoticeStatus = t("無法確認提醒或保存提醒紀錄。", "Could not confirm the alert or save its history.")
                }
            }
        }
    }

    private func saveQuotaNotice(_ store: SQLiteTrafficStore, candidate: QuotaNotificationCandidate, level: Int? = nil) async throws {
        guard historyMaintenance.beginWrite() else { return }
        defer { historyMaintenance.endWrite() }
        try await store.recordQuotaNotificationAccepted(candidate, level: level)
    }

    /// Quiesce sampling, drain an in-flight writer, and checkpoint one final sample.
    /// The app delegate independently bounds the time spent waiting for this work.
    public func finishLedgerBeforeTermination() async -> Bool {
        isPreparingForTermination = true
        timerTask?.cancel()
        while isSamplingInFlight || checkpointSchedule.isInFlight || isLocalHistoryMaintenanceBusy {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return false }
        }
        guard !Task.isCancelled else { return false }
        await refreshAsync()
        guard !Task.isCancelled else { return false }
        return await checkpointLedger(immediate: true, duringTermination: true)
    }

    @discardableResult
    private func checkpointLedger(immediate: Bool = false, duringTermination: Bool = false) async -> Bool {
        guard !isPreparingForTermination || duringTermination else { return false }
        guard !isDeletingAllData, checkpointSchedule.begin(at: ProcessInfo.processInfo.systemUptime, immediate: immediate) else {
            return false
        }
        var outcome: LedgerCheckpointSchedule.Outcome = .deferred
        defer { checkpointSchedule.finish(at: ProcessInfo.processInfo.systemUptime, outcome: outcome) }

        if !canRestoreLedger {
            do {
                let dbURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/NCHUNetGuard/netguard.sqlite")
                let opened = try await SQLiteTrafficStore.openForCheckpoint(path: dbURL.path)
                guard (!isPreparingForTermination || duringTermination), !Task.isCancelled else { return false }
                store = opened
                // Migration can add stored history; finish before merging any session deltas.
                // A final save should not start an unrelated legacy import.
                if !duringTermination { await migrateLegacyStateIfPresent(force: false) }
                canRestoreLedger = true
                if !duringTermination {
                    await refreshAsync()
                    await loadAuditHistoryFromSQLite()
                }
            } catch {
                outcome = .failed
                ledgerPersistenceIssue = t(
                    "無法開啟 SQLite 歷史資料庫：\(error.localizedDescription)",
                    "Could not open the SQLite traffic database: \(error.localizedDescription)"
                )
                return false
            }
        }
        guard (!isPreparingForTermination || duringTermination), !Task.isCancelled else { return false }
        outcome = await persistLedgersToSQLite()
        if outcome == .saved || outcome == .morePending { ledgerPersistenceIssue = nil }
        return outcome == .saved
    }

    private func persistLedgersToSQLite() async -> LedgerCheckpointSchedule.Outcome {
        guard canRestoreLedger, !isPersistingInFlight, let store, historyMaintenance.beginWrite() else { return .deferred }
        isPersistingInFlight = true
        defer {
            isPersistingInFlight = false
            historyMaintenance.endWrite()
        }
        let generation = storageGeneration
        var hadError = false

        for dateKey in scopedLedger.datesToRestore {
            do {
                let rows = try await store.fetchRowsForDate(dateKey)
                guard generation == storageGeneration, !isDeletingAllData else { return .deferred }
                let base = Dictionary(uniqueKeysWithValues: rows.map {
                    ($0.scope, ScopedTrafficBytes(rx: $0.rxBytes, tx: $0.txBytes))
                })
                scopedLedger.restore(dateKey: dateKey, base: base)
            } catch {
                hadError = true
                guard generation == storageGeneration else { return .deferred }
                ledgerPersistenceIssue = t(
                    "讀取 SQLite 流量紀錄失敗（\(dateKey)）：\(error.localizedDescription)",
                    "Failed to restore SQLite traffic for \(dateKey): \(error.localizedDescription)"
                )
            }
        }

        var wroteAny = false
        for write in scopedLedger.pendingWrites {
            do {
                guard generation == storageGeneration, !isDeletingAllData else { return .deferred }
                let rows = write.totals.map { scope, totals in
                    DailyTrafficRow(dateKey: write.dateKey, scope: scope, rxBytes: totals.rx, txBytes: totals.tx)
                }
                try await store.upsertDailyMonotonicBatch(rows)
                guard generation == storageGeneration, !isDeletingAllData else { return .deferred }
                scopedLedger.acknowledge(write)
                wroteAny = true
            } catch {
                hadError = true
                guard generation == storageGeneration else { return .deferred }
                ledgerPersistenceIssue = t(
                    "寫入 SQLite 流量失敗（\(write.dateKey)）：\(error.localizedDescription)",
                    "Failed to persist SQLite traffic for \(write.dateKey): \(error.localizedDescription)"
                )
            }
        }
        if (wroteAny || ledgerPersistenceIssue != nil) && activeVisibleSurfaces > 0 && !isPreparingForTermination {
            await reloadSQLiteHistory()
        }
        if hadError { return .failed }
        return scopedLedger.pendingWrites.isEmpty && scopedLedger.datesToRestore.isEmpty ? .saved : .morePending
    }

    public func reloadSQLiteHistory() async {
        guard !isDeletingAllData, !isPreparingForTermination else { return }
        let keys = tracker.recentDateKeys(endingAt: Date(), limitDays: 14)
        guard let store, let start = keys.first, let end = keys.last else {
            trafficHistory = .unavailable
            return
        }
        historyRequest &+= 1
        let request = historyRequest
        let generation = storageGeneration
        do {
            let rows = try await store.fetchDailyRows(in: start...end)
            guard generation == storageGeneration, request == historyRequest, !isDeletingAllData else { return }
            trafficHistory = .loaded(DailyTrafficHistory(dateKeys: keys, rows: rows))
        } catch {
            guard generation == storageGeneration, request == historyRequest, !isDeletingAllData else { return }
            trafficHistory = .unavailable
        }
    }

    private func updateMenuBarImage(quotaTitle: String, forceNotify: Bool = false) {
        switch menuBarStyle {
        case .compactQuota:
            if menuBarImage != nil { menuBarImage = nil }
            lastSparklineSignature = nil
            onMenuBarVisualUpdate?(.compactQuota, quotaTitle, nil)
        case .sparklineSpeed:
            if let rendered = MenuBarSparklineRenderer.renderIfChanged(
                trend: liveTrend,
                quotaLabel: nil,
                previousSignature: forceNotify ? nil : lastSparklineSignature
            ) {
                lastSparklineSignature = rendered.signature
                menuBarImage = rendered.image
                onMenuBarVisualUpdate?(.sparklineSpeed, quotaTitle, rendered.image)
            }
        case .sparklineSpeedAndQuota:
            if let rendered = MenuBarSparklineRenderer.renderIfChanged(
                trend: liveTrend,
                quotaLabel: quotaTitle,
                previousSignature: forceNotify ? nil : lastSparklineSignature
            ) {
                lastSparklineSignature = rendered.signature
                menuBarImage = rendered.image
                onMenuBarVisualUpdate?(.sparklineSpeedAndQuota, quotaTitle, rendered.image)
            }
        }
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

    func liveRateText(_ bytesPerSecond: Double?) -> String {
        bytesPerSecond.map { Self.formatBitsPerSec($0) } ?? t("未量測", "Not measured")
    }

    func interfaceRateText(_ name: String) -> String {
        guard let rate = liveRateSnapshot.byInterface[name] else { return liveRateText(nil) }
        return "\(liveRateText(rate.rxBytesPerSecond)) / \(liveRateText(rate.txBytesPerSecond))"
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
