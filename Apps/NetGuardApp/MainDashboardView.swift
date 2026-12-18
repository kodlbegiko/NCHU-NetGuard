import AppMonitor
import Charts
import DataStore
import Diagnostics
import NetGuardCore
import PredictionEngine
import SwiftUI
import TrafficEngine

enum DashboardSection: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case analytics = "Analytics"
    case connections = "Connections"
    case applications = "Applications"
    case automation = "Automation"
    case diagnostics = "Diagnostics"

    var id: String { rawValue }

    func title(for lang: AppLanguage) -> String {
        switch (self, lang) {
        case (.overview, .zhHant): return "總覽"
        case (.overview, .en): return "Overview"
        case (.analytics, .zhHant): return "歷史統計"
        case (.analytics, .en): return "Analytics"
        case (.connections, .zhHant): return "網卡連線"
        case (.connections, .en): return "Connections"
        case (.applications, .zhHant): return "應用程式"
        case (.applications, .en): return "Applications"
        case (.automation, .zhHant): return "自動化與設定"
        case (.automation, .en): return "Settings"
        case (.diagnostics, .zhHant): return "診斷與復原"
        case (.diagnostics, .en): return "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .analytics: return "chart.bar.xaxis"
        case .connections: return "network"
        case .applications: return "app.badge.checkmark"
        case .automation: return "slider.horizontal.3"
        case .diagnostics: return "stethoscope"
        }
    }
}

// MARK: - Reusable Glassmorphic Components

private struct GlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        let fillColor: Color = colorScheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.88)
        let strokeColor: Color = colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
        let shadowColor: Color = Color.black.opacity(colorScheme == .dark ? 0.22 : 0.05)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(fillColor))
            .overlay(shape.stroke(strokeColor, lineWidth: 1))
            .shadow(color: shadowColor, radius: 10, x: 0, y: 4)
    }
}

private struct IconBubble: View {
    let systemName: String
    let tint: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.16))
                .frame(width: 34, height: 34)
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
        }
    }
}

private struct StatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.28), lineWidth: 0.8))
    }
}

// MARK: - Main Dashboard View

struct MainDashboardView: View {
    @Bindable var viewModel: NetGuardViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedSection: DashboardSection = .overview
    @State private var showDeleteAllConfirm: Bool = false

    private let downloadBlue = Color(red: 0.14, green: 0.62, blue: 1.0)
    private let uploadMagenta = Color(red: 0.88, green: 0.28, blue: 0.96)
    private let totalIndigo = Color(red: 0.48, green: 0.52, blue: 0.98)
    private let safeEmerald = Color(red: 0.16, green: 0.80, blue: 0.55)
    private let warnAmber = Color(red: 0.96, green: 0.68, blue: 0.14)
    private let dangerRed = Color(red: 0.95, green: 0.30, blue: 0.34)

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    IconBubble(systemName: "shield.lefthalf.filled", tint: downloadBlue)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("NetGuard")
                            .font(.system(size: 15, weight: .bold))
                        Text(viewModel.t("管理中心 v4.5", "Dashboard v4.5"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                List(DashboardSection.allCases, selection: $selectedSection) { section in
                    Label(section.title(for: viewModel.language), systemImage: section.systemImage)
                        .font(.subheadline.weight(.medium))
                        .padding(.vertical, 3)
                        .tag(section)
                }
                .listStyle(.sidebar)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let banner = viewModel.statusBannerMessage {
                        let bannerTint = viewModel.statusBannerIsError ? dangerRed : safeEmerald
                        HStack(spacing: 8) {
                            Image(systemName: viewModel.statusBannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(bannerTint)
                            Text(banner).font(.caption)
                            Spacer()
                            Button(viewModel.t("關閉", "Dismiss")) { viewModel.statusBannerMessage = nil }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                        .padding(10)
                        .background(bannerTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    switch selectedSection {
                    case .overview:
                        overviewSection
                    case .analytics:
                        analyticsSection
                            .task { await viewModel.reloadSQLiteHistory() }
                    case .connections:
                        connectionsSection
                    case .applications:
                        applicationsSection
                    case .automation:
                        automationSection
                    case .diagnostics:
                        diagnosticsSection
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 22)
            }
            .background { ambientBackground }
            .navigationTitle(selectedSection.title(for: viewModel.language))
            .toolbar {
                ToolbarItemGroup {
                    Button {
                        viewModel.refreshNow()
                        Task { await viewModel.loadHistoryAndRefreshProviders() }
                    } label: {
                        Label(viewModel.t("重新整理", "Refresh"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        NSApp.terminate(nil)
                    } label: {
                        Label(viewModel.t("退出", "Quit"), systemImage: "power")
                    }
                    .help(viewModel.t("退出 NCHU-NetGuard", "Quit NCHU-NetGuard"))
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .onAppear {
            viewModel.beginUISurface()
            if let target = DashboardSection(rawValue: viewModel.requestedDashboardTab) {
                selectedSection = target
            }
        }
        .onDisappear {
            viewModel.endUISurface()
        }
        .onChange(of: viewModel.requestedDashboardTab) { _, newValue in
            if let target = DashboardSection(rawValue: newValue) {
                selectedSection = target
            }
        }
    }

    private var ambientBackground: some View {
        let baseColor: Color = colorScheme == .dark
            ? Color(red: 0.05, green: 0.07, blue: 0.10)
            : Color(red: 0.94, green: 0.96, blue: 0.98)
        let topGlow: Color = downloadBlue.opacity(colorScheme == .dark ? 0.11 : 0.08)
        let bottomGlow: Color = uploadMagenta.opacity(colorScheme == .dark ? 0.07 : 0.04)
        return ZStack {
            baseColor
            RadialGradient(
                colors: [topGlow, .clear],
                center: .top,
                startRadius: 20,
                endRadius: 420
            )
            RadialGradient(
                colors: [bottomGlow, .clear],
                center: .bottomTrailing,
                startRadius: 20,
                endRadius: 360
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - 1. 總覽 (Overview)
    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Hero Header Card
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        IconBubble(systemName: "shield.lefthalf.filled", tint: downloadBlue)
                        Text(viewModel.selectedProfileChoice.title(for: viewModel.language))
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 12)
                        Picker(viewModel.t("查看帳本", "View ledger"), selection: $viewModel.selectedProfileChoice) {
                            ForEach(NetworkProfileChoice.allCases) { choice in
                                Text(choice.title(for: viewModel.language)).tag(choice)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 230)
                    }

                    HStack(spacing: 8) {
                        let modePillText = viewModel.executionModeLabel
                        let modePillTint: Color = {
                            if viewModel.isInSafeMode { return dangerRed }
                            if viewModel.autoFailoverEnabled && viewModel.automationAuthorized && !viewModel.dryRunOnly { return safeEmerald }
                            if viewModel.autoFailoverEnabled || viewModel.lidGuardEnabled { return warnAmber }
                            return downloadBlue
                        }()
                        StatusPill(text: modePillText, tint: modePillTint)
                        let confLabel: String = {
                            switch viewModel.classificationConfidence {
                            case .confirmed: return viewModel.t("分類已確認", "Confirmed")
                            case .inferred: return viewModel.t("分類推論", "Inferred")
                            case .unknown: return viewModel.t("未確認", "Unverified")
                            }
                        }()
                        let confTint: Color = viewModel.classificationConfidence == .confirmed ? safeEmerald : (viewModel.classificationConfidence == .inferred ? totalIndigo : warnAmber)
                        StatusPill(text: confLabel, tint: confTint)
                        if viewModel.hasPendingRecoverySnapshot && !viewModel.isInSafeMode {
                            StatusPill(text: viewModel.t("待復原快照", "Pending Snapshot"), tint: dangerRed)
                        }
                        Spacer(minLength: 8)
                        Text(viewModel.t("目前偵測：", "Detected: ") + viewModel.detectedProfileChoice.title(for: viewModel.language))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(viewModel.t("跟隨目前網路", "Follow current network")) {
                            viewModel.followDetectedLedger()
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            // 3 Hero Quota KPI Cards
            if let quota = viewModel.reconciledQuota {
                HStack(spacing: 14) {
                    quotaKPICard(title: viewModel.t("下載配額", "Download Quota"), icon: "arrow.down.circle.fill", accent: downloadBlue, dimension: quota.download)
                    quotaKPICard(title: viewModel.t("上傳配額", "Upload Quota"), icon: "arrow.up.circle.fill", accent: uploadMagenta, dimension: quota.upload)
                    quotaKPICard(title: viewModel.t("今日總計", "Today's Total"), icon: "chart.pie.fill", accent: totalIndigo, dimension: quota.total)
                }
            }

            // Connection Quality, Ping, Jitter, Loss, IP/Gateway/DNS & On-Demand Speed Test
            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        HStack(spacing: 8) {
                            IconBubble(systemName: "waveform.path.ecg", tint: safeEmerald)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(viewModel.t("連線品質與即時測速", "Connection Quality & Speed Test"))
                                    .font(.subheadline.weight(.semibold))
                                Text(viewModel.t("探測目標 1.1.1.1 • 點擊測速才會消耗 1 MiB 探測流量", "Target 1.1.1.1 • Speed test runs on demand only (1 MiB)"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let score = viewModel.linkQualityScore {
                            StatusPill(
                                text: "\(viewModel.t("品質", "Score")) \(score.score) / 100",
                                tint: score.score >= 80 ? safeEmerald : (score.score >= 50 ? warnAmber : dangerRed)
                            )
                        }
                        Button {
                            Task { await viewModel.runSpeedTestNow() }
                        } label: {
                            HStack(spacing: 5) {
                                if viewModel.isRunningSpeedTest {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "speedometer")
                                }
                                Text(viewModel.isRunningSpeedTest ? viewModel.t("測速中...", "Testing...") : viewModel.t("一鍵測速", "Speed Test"))
                            }
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(downloadBlue)
                        .disabled(viewModel.isRunningSpeedTest)
                    }

                    HStack(spacing: 12) {
                        qualityMiniMetric(
                            title: viewModel.t("Ping 延遲", "Ping Latency"),
                            value: viewModel.pingLatencyMs.map { String(format: "%.1f ms", $0) } ?? viewModel.t("偵測中", "Probing"),
                            tint: (viewModel.pingLatencyMs ?? 999) < 40 ? safeEmerald : ((viewModel.pingLatencyMs ?? 999) < 120 ? warnAmber : dangerRed)
                        )
                        qualityMiniMetric(
                            title: viewModel.t("抖動 Jitter", "Jitter"),
                            value: viewModel.pingJitterMs.map { String(format: "%.1f ms", $0) } ?? "—",
                            tint: downloadBlue
                        )
                        qualityMiniMetric(
                            title: viewModel.t("封包遺失", "Packet Loss"),
                            value: viewModel.packetLossPercent.map { String(format: "%.0f%%", $0) } ?? "—",
                            tint: (viewModel.packetLossPercent ?? 0) == 0 ? safeEmerald : dangerRed
                        )
                        qualityMiniMetric(
                            title: viewModel.t("下載測速", "Download Speed"),
                            value: viewModel.speedTestDownloadMbps.map { String(format: "%.1f Mbps", $0) } ?? viewModel.t("未測速", "Not Run"),
                            tint: totalIndigo
                        )
                    }

                    Divider().overlay(Color.white.opacity(0.08))

                    HStack(spacing: 18) {
                        Label("\(viewModel.t("網卡", "NIC")) \(viewModel.primaryInterfaceName)", systemImage: "cable.connector")
                        Label("IP \(viewModel.localIPv4)", systemImage: "network")
                        Label("\(viewModel.t("閘道", "Gateway")) \(viewModel.defaultGateway)", systemImage: "arrow.triangle.turn.up.right.diamond")
                        if let firstDNS = viewModel.dnsServers.first {
                            Label("DNS \(firstDNS)", systemImage: "server.rack")
                        }
                    }
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            // Live 60s Trend + Prediction Side-by-Side
            HStack(alignment: .top, spacing: 14) {
                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(viewModel.t("即時流量趨勢（近 60 秒）", "Live Traffic Trend (Last 60s)"))
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("\(viewModel.t("峰值", "Peak")) \(viewModel.liveRateText(viewModel.peakRateBytesPerSec))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 20) {
                            Label(viewModel.liveRateText(viewModel.liveRateSnapshot.physical?.rxBytesPerSecond), systemImage: "arrow.down")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(downloadBlue)
                            Label(viewModel.liveRateText(viewModel.liveRateSnapshot.physical?.txBytesPerSecond), systemImage: "arrow.up")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(uploadMagenta)
                        }

                        LiveTrafficTrendChart(points: viewModel.liveTrendPoints, download: downloadBlue, upload: uploadMagenta)
                            .accessibilityLabel(viewModel.t("近 60 秒即時下載與上傳趨勢圖", "Download and upload in the last 60 seconds"))
                            .frame(height: 110)
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(viewModel.t("預測與校方查詢", "Forecast & Campus Lookups"))
                            .font(.subheadline.weight(.semibold))

                        if let fc = viewModel.forecast {
                            forecastMetric(fc)
                        }

                        if let an = viewModel.anomaly {
                            anomalyMetric(an)
                        }

                        if let quota = viewModel.reconciledQuota {
                            let localStale = (quota.localFreshness == .stale)
                            let isListed = (quota.providerFreshness == .fresh && quota.providerListingState == .exact)
                            let isNotListed = (quota.providerFreshness == .fresh && quota.providerListingState == .notListed)
                            let pillText: String = localStale
                                ? "LOCAL STALE"
                                : (isListed ? "LISTED" : (isNotListed ? "NOT LISTED" : quota.providerFreshness.rawValue.uppercased()))
                            let pillTint: Color = localStale
                                ? warnAmber
                                : (isListed ? downloadBlue : warnAmber)
                            let campusDesc: String = {
                                if isListed { return viewModel.t("校方榜單有此 IP（計量時窗未驗證）", "IP listed by campus (measurement window unverified)") }
                                if isNotListed { return viewModel.t("校方未上榜（非 0 GB）", "Not listed (not 0 GB)") }
                                return "\(viewModel.t("校方", "Campus")) \(quota.providerFreshness.rawValue)"
                            }()
                            metricRow(
                                label: viewModel.t("本機 / 校方資料", "Local / Campus Data"),
                                value: "\(viewModel.t("本機", "Local")) \(quota.localFreshness.rawValue)\(localStale ? viewModel.t(" (估計下限)", " (lower bound)") : "") • \(campusDesc)",
                                pillText: pillText,
                                pillTint: pillTint
                            )
                        }

                        if viewModel.selectedProfileChoice == .nchuDormWired {
                            metricRow(
                                label: viewModel.t("配額門檻與換日說明", "Policy & Rollover Basis"),
                                value: viewModel.t(
                                    "7/4 GB 保守提醒（2023 計資公告；二村公約第 26 條為 8/5 GB 並於 05:00 恢復限速）。本機帳本依午夜 00:00 換日，05:00 恢復限速不等於確認歸零。",
                                    "Conservative 7/4 GB reminder (2023 CC notice; Dorm 2 Art. 26 lists 8/5 GB, throttle lifted 05:00). Local ledger resets at 00:00; 05:00 lift ≠ confirmed counter reset."
                                ),
                                pillText: "POLICY",
                                pillTint: downloadBlue,
                                wrapsValue: true
                            )
                        }

                        let block = blocklistPresentation
                        metricRow(
                            label: viewModel.t("計中鎖卡名單", "Campus Blocklist"),
                            value: block.value,
                            pillText: block.pill,
                            pillTint: block.tint
                        )
                    }
                }
            }
        }
    }

    private var blocklistPresentation: (value: String, pill: String, tint: Color) {
        guard let status = viewModel.blockStatus else {
            return (viewModel.t("尚未檢測", "Not checked"), "UNKNOWN", warnAmber)
        }
        switch status.freshness {
        case .unknown:
            return (viewModel.t("無法確認鎖卡狀態", "Blocklist status unavailable"), "UNKNOWN", warnAmber)
        case .stale:
            let time = status.observedAt.formatted(date: .omitted, time: .shortened)
            return (viewModel.t("上次查詢已過期（\(time)）", "Previous lookup expired (\(time))"), "STALE", warnAmber)
        case .fresh:
            if status.isBlocked {
                let label = viewModel.t("榜單顯示已鎖卡", "Listed as blocked")
                let reason = status.reason.map { ": \($0)" } ?? ""
                return (label + reason, "BLOCKED", dangerRed)
            }
            return (viewModel.t("此次查詢未見鎖卡紀錄", "Not listed in this lookup"), "NOT LISTED", downloadBlue)
        }
    }

    private func quotaKPICard(title: String, icon: String, accent: Color, dimension: DimensionQuotaStatus) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon).foregroundStyle(accent)
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer()
                    if let ratio = dimension.usageRatio {
                        StatusPill(text: String(format: "%.1f%%", ratio * 100), tint: tintForAlert(dimension.alertLevel, fallback: accent))
                    } else if dimension.limitBytes != nil || dimension.alertLevel == .unknown || viewModel.selectedProfileChoice == .unclassified {
                        // R5: Metered profile with unknown usage MUST show Unknown, never green Unmetered
                        StatusPill(text: viewModel.t("未確認", "Unknown"), tint: warnAmber)
                    } else {
                        StatusPill(text: viewModel.t("無上限", "Unmetered"), tint: safeEmerald)
                    }
                }

                let unavailable = viewModel.reconciledQuota?.localFreshness == .unknown
                let amount = NetGuardViewModel.formatBytes(dimension.localUsedBytes)
                Text(unavailable
                     ? (dimension.localUsedBytes == 0 ? viewModel.t("未量測", "Not measured") : viewModel.t("已記錄 ", "Recorded ") + amount)
                     : amount)
                    .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(accent)

                if let ratio = dimension.usageRatio {
                    ProgressView(value: min(max(ratio, 0), 1))
                        .tint(tintForAlert(dimension.alertLevel, fallback: accent))
                }

                if let rem = dimension.conservativeRemainingBytes {
                    let prefix = dimension.isLowerBoundEstimate ? "≤ " : ""
                    Text("\(viewModel.t("剩餘", "Remaining")) \(prefix)\(NetGuardViewModel.formatBytes(rem))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if dimension.limitBytes != nil || dimension.alertLevel == .unknown || viewModel.selectedProfileChoice == .unclassified {
                    Text(viewModel.t("配額狀態未知，尚無法判定剩餘量", "Quota status unknown; remaining budget unavailable"))
                        .font(.caption)
                        .foregroundStyle(warnAmber)
                } else {
                    Text(viewModel.t("目前網路未設定配額限制", "No quota limit for this profile"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func qualityMiniMetric(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(tint)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(colorScheme == .dark ? 0.04 : 0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func forecastMetric(_ forecast: ForecastResult) -> some View {
        let beyondToday = forecast.limit == .localDayEndsFirst
        let countdown = forecast.estimatedSecondsToQuota.map { NetGuardViewModel.formatDuration($0, language: viewModel.language) }
        return metricRow(
            label: viewModel.t("下載門檻預估", "Download Threshold Estimate"),
            value: beyondToday
                ? viewModel.t("本地午夜之後（依目前速率）", "Past local midnight at this rate")
                : (countdown ?? viewModel.t("未知", "Unknown")),
            pillText: beyondToday ? viewModel.t("帳本時窗", "LOCAL DAY") : forecast.confidence.rawValue.uppercased(),
            pillTint: beyondToday || forecast.confidence == .unknown ? warnAmber : downloadBlue,
            wrapsValue: true
        )
    }

    private func anomalyMetric(_ report: AnomalyReport) -> some View {
        let value: String
        let pill: String
        let tint: Color
        switch report.assessment {
        case .insufficientData:
            value = viewModel.t("未量測或基準樣本不足", "Not enough measured samples")
            pill = viewModel.t("待觀測", "WAITING")
            tint = warnAmber
        case .noSpike:
            value = viewModel.t("這筆量測未見高流量突波", "No spike in the measured interval")
            pill = viewModel.t("未見突波", "NO SPIKE")
            tint = safeEmerald
        case .spike:
            value = viewModel.t("偵測到高流量突波", "Traffic spike detected")
            pill = viewModel.t("突波", "SPIKE")
            tint = dangerRed
        }
        return metricRow(label: viewModel.t("下載突波偵測", "Download Spike Detection"), value: value,
                         pillText: pill, pillTint: tint, wrapsValue: true)
    }

    private func metricRow(label: String, value: String, pillText: String, pillTint: Color, wrapsValue: Bool = false) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(value)
                    .font(.caption.weight(.medium))
                    .lineLimit(wrapsValue ? nil : 1)
                    .fixedSize(horizontal: false, vertical: wrapsValue)
            }
            Spacer()
            StatusPill(text: pillText, tint: pillTint)
        }
        .accessibilityElement(children: .combine)
        .help(value)
    }

    private func tintForAlert(_ level: QuotaAlertLevel, fallback: Color) -> Color {
        switch level {
        case .normal: return fallback
        case .warning70: return warnAmber
        case .strongWarning85: return .orange
        case .critical95: return dangerRed
        case .unknown: return .gray
        }
    }

    // MARK: - 2. 歷史統計 (Analytics)
    private var recordedDaysLabel: String {
        guard case .loaded(let history) = viewModel.trafficHistory else { return "—" }
        return "\(history.recordedDays.count) / \(history.dateKeys.count)"
    }

    @ViewBuilder
    private var trafficHistoryBody: some View {
        switch viewModel.trafficHistory {
        case .loading:
            ProgressView(viewModel.t("讀取本機流量紀錄…", "Loading local traffic history…"))
        case .unavailable:
            Text(viewModel.t("無法讀取本機流量紀錄。", "Local traffic history is unavailable."))
                .foregroundStyle(warnAmber)
        case .loaded(let history):
            if history.recordedDays.isEmpty {
                Text(viewModel.t("近 14 日沒有可分日的已存流量紀錄。", "No saved, date-attributed traffic in the last 14 days."))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                trafficHistoryChart(history)
                if history.missingDayCount > 0 {
                    Text(viewModel.t("空白的 \(history.missingDayCount) 天沒有可分日的已存紀錄，不代表用量為 0。",
                                     "\(history.missingDayCount) blank days have no date-attributed record, not zero usage."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func trafficHistoryChart(_ history: DailyTrafficHistory) -> some View {
        let dateName = viewModel.t("日期", "Date")
        let labelDays = history.dateKeys.enumerated().compactMap { index, key in
            (index == 0 || (history.dateKeys.count - 1 - index).isMultiple(of: 4)) ? key : nil
        }
        return Chart(history.recordedDays, id: \.dateKey) { row in
            if row.totalBytes == 0 {
                PointMark(x: .value(dateName, row.dateKey), y: .value("MiB", 0.0))
                    .foregroundStyle(downloadBlue)
            } else {
                BarMark(
                    x: .value(dateName, row.dateKey),
                    y: .value("MiB", Double(row.totalBytes) / 1_048_576.0)
                )
                .foregroundStyle(
                    LinearGradient(colors: [downloadBlue, totalIndigo], startPoint: .top, endPoint: .bottom)
                )
                .cornerRadius(6)
            }
        }
        .chartXScale(domain: history.dateKeys)
        .chartXAxis {
            AxisMarks(values: labelDays) { value in
                AxisTick()
                if let key = value.as(String.self) {
                    AxisValueLabel { Text(String(key.suffix(5))) }
                }
            }
        }
        .frame(height: 220)
        .accessibilityLabel(viewModel.t("近 14 日實體流量趨勢", "Physical traffic chart for the last 14 days"))
    }

    private var analyticsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                GlassCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.t("今日下載", "Today's Download")).font(.caption).foregroundStyle(.secondary)
                        Text(NetGuardViewModel.formatBytes(viewModel.physicalRxBytes))
                            .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(downloadBlue)
                    }
                }
                GlassCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.t("今日上傳", "Today's Upload")).font(.caption).foregroundStyle(.secondary)
                        Text(NetGuardViewModel.formatBytes(viewModel.physicalTxBytes))
                            .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(uploadMagenta)
                    }
                }
                GlassCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.t("近 14 日有紀錄", "Recorded in Last 14 Days")).font(.caption).foregroundStyle(.secondary)
                        Text(recordedDaysLabel)
                            .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(totalIndigo)
                    }
                }
            }

            if viewModel.unclassifiedTotalBytes > 0 {
                GlassCard {
                    HStack(spacing: 10) {
                        IconBubble(systemName: "questionmark.circle", tint: warnAmber)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(viewModel.t("未分類流量（不列入配額帳本）", "Unclassified traffic (excluded from quota ledgers)"))
                                .font(.caption.weight(.semibold))
                            Text(viewModel.t("網路歸屬未確認或切換期間的流量另計，不代表所有次要網卡都未分類。", "Unconfirmed or in-transition traffic is tracked separately; secondary adapters can have their own ledger."))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(text: NetGuardViewModel.formatBytes(viewModel.unclassifiedTotalBytes), tint: warnAmber)
                    }
                }
            }

            GlassCard {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(viewModel.t("本機用量提醒", "Local usage alerts")).font(.subheadline.weight(.semibold))
                        Text(viewModel.t("有線宿網與校園 Wi-Fi 的上傳、下載達 70%、85%、95% 時由 macOS 提醒。預設關閉，不改動網路。", "Optional macOS alerts at 70%, 85%, and 95% for recorded campus download or upload. Network settings are never changed."))
                            .font(.caption).foregroundStyle(.secondary)
                        if let status = viewModel.quotaNoticeStatus {
                            Text(status).font(.caption).foregroundStyle(warnAmber)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        Button(viewModel.quotaNoticesEnabled ? viewModel.t("關閉", "Disable") : viewModel.t("啟用", "Enable")) {
                            Task { await viewModel.setQuotaNoticesEnabled(!viewModel.quotaNoticesEnabled) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.quotaNoticePermissionPending)
                        if viewModel.quotaNoticesEnabled {
                            Button(viewModel.t("送出測試通知", "Send test notification")) {
                                Task { await viewModel.previewQuotaNotice() }
                            }
                            .buttonStyle(.borderless)
                            .disabled(viewModel.quotaNoticePreviewPending)
                        }
                    }
                }
            }

            if viewModel.crossDayUnassignedBytes > 0 {
                Text(viewModel.t("跨午夜未能分日：", "Traffic spanning midnight, date unresolved: ")
                     + NetGuardViewModel.formatBytes(viewModel.crossDayUnassignedBytes))
                    .font(.caption)
                    .foregroundStyle(warnAmber)
            }
            if let issue = viewModel.ledgerPersistenceIssue {
                GlassCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(viewModel.t("本機存檔暫停，會自動重試", "Local saving paused; will retry"),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(warnAmber)
                        Text(viewModel.t("尚未入庫的流量暫留在這次執行中。", "Traffic not yet written is kept for this run."))
                            .font(.caption)
                        Text(issue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text(viewModel.t("用量僅涵蓋 App 已取樣的區間。App 關閉、讀取失敗或跨午夜時，日帳可能不完整。", "Totals cover sampled intervals only. Quitting, read failures, and midnight boundaries can leave incomplete daily totals."))
                .font(.caption)
                .foregroundStyle(.secondary)

            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(viewModel.t("近 14 日實體流量（MiB）", "Physical Traffic, Last 14 Days (MiB)"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button {
                            Task { await viewModel.copyCSVToClipboard() }
                        } label: {
                            Label(viewModel.t("複製 365 日 CSV", "Copy 365-Day CSV"), systemImage: "doc.on.doc")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                    }

                    trafficHistoryBody
                }
            }

            // R4.1 Legacy Migration & R4.5 Data Retention / Deletion Controls
            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        IconBubble(systemName: "externaldrive.badge.timemachine", tint: totalIndigo)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(viewModel.t("資料保留、舊版遷移與隱私清除", "Data Retention, Legacy Migration & Deletion"))
                                .font(.subheadline.weight(.semibold))
                            Text(viewModel.t("所有流量與稽核紀錄皆僅存於本機 SQLite，可隨時依天數清理或完整刪除。", "All traffic and audit logs stay local in SQLite; prune by retention window or wipe anytime."))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    Divider().overlay(Color.white.opacity(0.08))

                    HStack(spacing: 12) {
                        Text(viewModel.t("保留天數：", "Retention Window:"))
                            .font(.caption.weight(.medium))
                        Picker("", selection: $viewModel.retentionDays) {
                            Text("30 \(viewModel.t("天", "days"))").tag(30)
                            Text("90 \(viewModel.t("天", "days"))").tag(90)
                            Text("180 \(viewModel.t("天", "days"))").tag(180)
                            Text("365 \(viewModel.t("天", "days"))").tag(365)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 280)

                        Button {
                            Task { await viewModel.applyRetentionPolicyNow() }
                        } label: {
                            Label(viewModel.t("立即清理逾期資料", "Prune Now"), systemImage: "scissors")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isLocalHistoryMaintenanceBusy)
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await viewModel.migrateLegacyStateIfPresent(force: true) }
                        } label: {
                            Label(viewModel.t("匯入舊版 v3.x 流量狀態", "Import Legacy v3.x State"), systemImage: "square.and.arrow.down")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isLocalHistoryMaintenanceBusy)

                        if let status = viewModel.legacyMigrationStatus {
                            Text(status)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button(role: .destructive) {
                            showDeleteAllConfirm = true
                        } label: {
                            Label(viewModel.t("清除所有本機資料", "Delete All Local Data"), systemImage: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isLocalHistoryMaintenanceBusy)
                        .tint(dangerRed)
                        .confirmationDialog(
                            viewModel.t("確定要刪除所有本機流量與稽核紀錄嗎？", "Delete all local traffic history and audit logs?"),
                            isPresented: $showDeleteAllConfirm,
                            titleVisibility: .visible
                        ) {
                            Button(viewModel.t("確認清除", "Delete All"), role: .destructive) {
                                Task { await viewModel.deleteAllLocalDataNow() }
                            }
                            Button(viewModel.t("取消", "Cancel"), role: .cancel) {}
                        } message: {
                            Text(viewModel.t(
                                "永久清除本機流量、通知紀錄與稽核。舊版檔案不會刪除，但之後不再自動匯入。",
                                "Permanently clears local traffic, notification records, and audit history. The legacy file is not deleted, but it will no longer be imported automatically."
                            ))
                        }
                    }

                    if viewModel.isLocalHistoryMaintenanceBusy {
                        ProgressView(viewModel.t("正在處理本機紀錄…", "Working on local history…"))
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - 3. 網卡連線 (Connections)
    private var connectionsSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(viewModel.t("各網卡 64-bit 即時計數（VPN 與虛擬介面自動去重）", "Per-Interface 64-bit Counters (VPN & Virtual Deduplicated)"))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    StatusPill(text: "NET_RT_IFLIST2", tint: downloadBlue)
                }

                Divider().overlay(Color.white.opacity(0.08))

                ForEach(viewModel.interfaceSummaries, id: \.interfaceName) { item in
                    HStack(spacing: 12) {
                        IconBubble(
                            systemName: item.kind == .physical ? "cable.connector" : (item.kind == .vpnTunnel ? "lock.shield" : "cpu"),
                            tint: item.kind.isCountedInPhysicalTotal ? downloadBlue : .secondary
                        )
                        Text(item.interfaceName)
                            .font(.body.monospaced().weight(.semibold))
                            .frame(width: 72, alignment: .leading)
                        StatusPill(
                            text: item.kind == .physical ? viewModel.t("實體計入", "Physical") : (item.kind == .vpnTunnel ? viewModel.t("VPN 去重", "VPN Dedup") : item.kind.rawValue),
                            tint: item.kind.isCountedInPhysicalTotal ? safeEmerald : .secondary
                        )
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("↓ \(NetGuardViewModel.formatBytes(item.rxBytes))   ↑ \(NetGuardViewModel.formatBytes(item.txBytes))")
                                .font(.caption.monospacedDigit().weight(.medium))
                            Text(viewModel.interfaceRateText(item.interfaceName))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    // MARK: - 4. 應用程式 (Applications)
    private var applicationsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(viewModel.t("應用程式耗流排行（自程序啟動累計，nettop）", "Top App Traffic (Since Process Launch, nettop)"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button(viewModel.t("立即採樣", "Sample Now")) {
                            Task { await viewModel.sampleAppTraffic() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let summary = viewModel.appTrafficSummary, !summary.topApps.isEmpty {
                        let maxVal = max(Double(summary.topApps.first?.totalBytes ?? 1), 1.0)
                        ForEach(summary.topApps, id: \.appName) { app in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(app.appName).font(.subheadline.weight(.medium))
                                    StatusPill(text: "\(viewModel.t("信心：", "Conf: "))\(app.confidence.rawValue)", tint: app.confidence == .high ? safeEmerald : warnAmber)
                                    Spacer()
                                    Text(NetGuardViewModel.formatBytes(app.totalBytes))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                }
                                ProgressView(value: min(Double(app.totalBytes) / maxVal, 1.0))
                                    .tint(downloadBlue)
                            }
                            .padding(.vertical, 3)
                        }
                        Divider().overlay(Color.white.opacity(0.08))
                        Text(viewModel.t("註：此處為各程序自啟動以來的累計流量（nettop），與上方今日網卡配額基準不同。", "Note: nettop reports per-process lifetime bytes since launch, distinct from today's NIC quota."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(viewModel.t("尚無應用程式流量樣本，點擊右上角「立即採樣」即可讀取。", "No app traffic sample yet. Click Sample Now to read nettop."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(viewModel.t("受保護工作流（Opt-In 豁免清單）", "Protected Workflows (Opt-In)"))
                        .font(.subheadline.weight(.semibold))
                    ForEach(viewModel.protectedWorkflows, id: \.id) { wf in
                        Toggle(isOn: Binding(
                            get: { wf.optIn },
                            set: { _ in viewModel.toggleWorkflow(id: wf.id) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(wf.name).font(.subheadline.weight(.medium))
                                Text("\(viewModel.t("比對關鍵字：", "Keywords: "))\(wf.matchKeywords.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                    }
                }
            }
        }
    }

    // MARK: - 5. 自動化與設定 (Automation & Settings)
    private var automationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCard {
                HStack(spacing: 12) {
                    IconBubble(systemName: "globe", tint: totalIndigo)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.t("介面語言 / Language", "Language / 介面語言"))
                            .font(.subheadline.weight(.semibold))
                        Text(viewModel.t("即時切換選單列與管理中心顯示語言。", "Switch Menu Bar and Dashboard language immediately."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $viewModel.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
            }

            GlassCard {
                HStack(spacing: 12) {
                    IconBubble(systemName: "menubar.rectangle", tint: downloadBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.t("選單列顯示樣式", "Menu Bar Display Style"))
                            .font(.subheadline.weight(.semibold))
                        Text(viewModel.t("可切換即時雙色波形＋雙行網速，或精簡配額模式（最省電）。", "Switch between live dual-color sparkline + speed or compact lowest-power quota mode."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $viewModel.menuBarStyle) {
                        ForEach(MenuBarDisplayStyle.allCases) { style in
                            Text(style.title(for: viewModel.language)).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 220)
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        IconBubble(systemName: "shield.checkered", tint: viewModel.dryRunOnly ? downloadBlue : safeEmerald)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(viewModel.t("執行模式與系統授權（R5.0 交易式引擎）", "Execution Mode & Consent (R5.0 Transactional Engine)"))
                                    .font(.subheadline.weight(.semibold))
                                let execPillText = viewModel.isInSafeMode
                                    ? "SAFE MODE"
                                    : (viewModel.dryRunOnly || !viewModel.automationAuthorized ? "DRY-RUN" : "LIVE")
                                let execPillTint = viewModel.isInSafeMode
                                    ? dangerRed
                                    : (viewModel.dryRunOnly || !viewModel.automationAuthorized ? warnAmber : safeEmerald)
                                StatusPill(text: execPillText, tint: execPillTint)
                            }
                            Text(viewModel.t("須同時關閉 Dry-Run 並開啟系統授權，才會透過 networksetup 寫入變更；寫入前必先建立可回滾快照。", "Live OS mutations require BOTH Dry-Run OFF and explicit authorization; every mutation captures a rollback snapshot first."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task { await viewModel.runAutomationDryRunPreview() }
                        } label: {
                            Label(viewModel.t("立即預演", "Dry-Run Preview"), systemImage: "play.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isRunningAutomationStep)
                    }

                    Divider().overlay(Color.white.opacity(0.08))

                    automationToggleRow(
                        icon: "doc.text.magnifyingglass",
                        tint: downloadBlue,
                        title: viewModel.t("僅預演模式（Dry-Run Only，預設開啟）", "Dry-Run Only Mode (Default ON)"),
                        subtitle: viewModel.t("僅評估策略並寫入稽核紀錄，不修改任何 macOS 網路設定。", "Evaluates policies and logs audit events without modifying macOS settings."),
                        isOn: $viewModel.dryRunOnly
                    )
                    automationToggleRow(
                        icon: "checkmark.seal.fill",
                        tint: safeEmerald,
                        title: viewModel.t("授權執行系統網路修改（networksetup）", "Authorize System Network Mutations (networksetup)"),
                        subtitle: viewModel.t("明確授權於自動切換時調整網路服務順序；失敗將自動回滾並進入 Safe Mode。", "Explicit opt-in for service-order failover with automatic rollback and Safe Mode protection."),
                        isOn: $viewModel.automationAuthorized
                    )

                    if let decision = viewModel.latestPolicyDecision {
                        Divider().overlay(Color.white.opacity(0.08))
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(viewModel.t("即時策略評估：", "Latest Policy Decision:"))
                                    .font(.caption.weight(.semibold))
                                StatusPill(text: decision.actionKind.rawValue.uppercased(), tint: downloadBlue)
                                StatusPill(text: viewModel.latestPowerRecommendation.rawValue, tint: totalIndigo)
                            }
                            Text(decision.reason)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if !viewModel.activeProtectedWorkflowNames.isEmpty {
                                Text("\(viewModel.t("偵測到受保護工作流（非必要切換將延後）：", "Active protected workflows (non-essential failover deferred): "))\(viewModel.activeProtectedWorkflowNames.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(safeEmerald)
                            }
                        }
                    }
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(viewModel.t("已接線自動化守護（Policy / Recovery / Power）", "Wired Automation Guards (Policy / Recovery / Power)"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusPill(text: viewModel.t("已接線", "Wired"), tint: safeEmerald)
                    }
                    Divider().overlay(Color.white.opacity(0.08))
                    automationToggleRow(
                        icon: "wifi",
                        tint: downloadBlue,
                        title: viewModel.t("配額 ≥ 95% 自動切換 Wi-Fi", "Auto Wi-Fi Failover at ≥ 95% Quota"),
                        subtitle: viewModel.t("透過 PolicyEvaluator 與 TransactionalRecoveryCoordinator 執行，失敗自動回滾。", "Evaluated by PolicyEvaluator and executed via TransactionalRecoveryCoordinator with rollback."),
                        isOn: $viewModel.autoFailoverEnabled
                    )
                    automationToggleRow(
                        icon: "moon.zzz.fill",
                        tint: uploadMagenta,
                        title: viewModel.t("闔蓋與離座閒置守護（僅建議，不終止程序）", "Lid & Idle Traffic Guard (Advisory Only)"),
                        subtitle: viewModel.t("透過 PowerStateCoordinator 與 WorkflowDetector 區分外接螢幕桌面模式。", "Uses PowerStateCoordinator and WorkflowDetector to distinguish clamshell desktop mode."),
                        isOn: $viewModel.lidGuardEnabled
                    )
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(viewModel.t("進階實驗開關（規劃中，目前停用）", "Advanced Experimental Guards (Planned, Disabled)"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusPill(text: viewModel.t("尚未接線", "Not Wired"), tint: warnAmber)
                    }
                    Divider().overlay(Color.white.opacity(0.08))
                    automationToggleRow(
                        icon: "arrow.triangle.branch",
                        tint: totalIndigo,
                        title: viewModel.t("雙網卡智慧分流（Split Routing）", "Dual-Interface Split Routing"),
                        subtitle: viewModel.t("僅在偵測到有效閘道時套用白名單路由。", "Applies allowlisted routes only when a valid gateway is discovered."),
                        isOn: $viewModel.splitRoutingEnabled
                    )
                    automationToggleRow(
                        icon: "hand.raised.fill",
                        tint: dangerRed,
                        title: viewModel.t("P2P 違規軟體溫和結束提醒", "P2P Graceful Terminate Guard"),
                        subtitle: viewModel.t("僅發送安全關閉訊號，絕不使用 SIGKILL。", "Sends graceful terminate requests only; never uses SIGKILL."),
                        isOn: $viewModel.p2pAutoTerminateEnabled
                    )
                }
                .disabled(true)
                .opacity(0.65)
            }
        }
    }

    private func automationToggleRow(icon: String, tint: Color, title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            IconBubble(systemName: icon, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel(title)
        }
    }

    // MARK: - 6. 診斷與復原 (Diagnostics)
    private var runningBuildCard: some View {
        let build = NativeBuildIdentity.current
        let version = build.version ?? viewModel.t("未標示", "Unmarked")
        let buildNumber = build.bundleBuild ?? "—"
        let source: String
        switch build.sourceState {
        case .clean:
            source = viewModel.t("建置時沒有未提交的變更。", "No uncommitted changes were detected at build time.")
        case .modified:
            source = viewModel.t("建置含未提交變更，下方提交僅是基準。", "This build contains local changes; the commit below is only its base.")
        case .unknown:
            source = viewModel.t("無法確認來源提交。", "Source revision could not be verified.")
        }
        return GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(viewModel.t("目前執行的版本", "Running App Build"))
                    .font(.subheadline.weight(.semibold))
                Text(viewModel.t("版本 \(version)（組建 \(buildNumber)）", "Version \(version) (build \(buildNumber))"))
                    .font(.caption)
                Text(build.gitCommit ?? viewModel.t("Git 提交未標示", "Git commit not recorded"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Text(source)
                    .font(.caption2)
                    .foregroundStyle(build.sourceState == .clean ? Color.secondary : warnAmber)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            runningBuildCard
            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        IconBubble(systemName: "arrow.counterclockwise.circle.fill", tint: viewModel.isInSafeMode ? dangerRed : safeEmerald)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(viewModel.t("交易復原與 Safe Mode 控制", "Transactional Recovery & Safe Mode"))
                                    .font(.subheadline.weight(.semibold))
                                StatusPill(
                                    text: viewModel.isInSafeMode ? "SAFE MODE ACTIVE" : "READY",
                                    tint: viewModel.isInSafeMode ? dangerRed : safeEmerald
                                )
                            }
                            Text(viewModel.hasPendingRecoverySnapshot
                                 ? viewModel.t("偵測到尚未提交的網路交易快照，可點擊下方按鈕還原至修改前狀態。", "An uncommitted network snapshot exists on disk; click Recover to restore original settings.")
                                 : viewModel.t("目前無未完成之交易快照，系統處於正常可復原狀態。", "No pending recovery snapshot on disk."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    HStack(spacing: 10) {
                        Button {
                            Task { await viewModel.recoverFromPendingSnapshotNow() }
                        } label: {
                            Label(viewModel.t("從快照復原網路設定", "Recover from Pending Snapshot"), systemImage: "arrow.uturn.backward.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(dangerRed)
                        .disabled(!viewModel.hasPendingRecoverySnapshot || viewModel.isRunningAutomationStep)

                        Button {
                            Task { await viewModel.exitSafeModeManuallyNow() }
                        } label: {
                            Label(viewModel.t("手動解除 Safe Mode", "Exit Safe Mode Manually"), systemImage: "lock.open")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!viewModel.isInSafeMode || viewModel.isRunningAutomationStep)

                        if viewModel.hasPendingRecoverySnapshot && viewModel.isInSafeMode {
                            Button(role: .destructive) {
                                Task { await viewModel.discardCorruptedSnapshotNow() }
                            } label: {
                                Label(viewModel.t("隔離損毀快照", "Quarantine Snapshot"), systemImage: "tray.and.arrow.down")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isRunningAutomationStep)
                        }
                    }
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(viewModel.t("系統與網路即時診斷", "Live System & Network Diagnostics"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button {
                            viewModel.copyRedactedDiagnosticsToClipboard()
                        } label: {
                            Label(viewModel.t("複製去識別化診斷 JSON", "Copy Redacted Diagnostics JSON"), systemImage: "doc.on.doc")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                    }

                    if let report = viewModel.diagnosticsReport {
                        ForEach(report.issues, id: \.code) { issue in
                            let tint: Color = issue.severity == .error ? dangerRed : (issue.severity == .warning ? warnAmber : safeEmerald)
                            HStack(alignment: .top, spacing: 10) {
                                IconBubble(
                                    systemName: issue.severity == .ok ? "checkmark.shield" : "exclamationmark.triangle",
                                    tint: tint
                                )
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(issue.code).font(.caption.monospaced().bold())
                                        StatusPill(text: issue.severity.rawValue.uppercased(), tint: tint)
                                    }
                                    Text(issue.summary).font(.caption)
                                    Text("\(viewModel.t("建議處理：", "Remediation: "))\(issue.remediation)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(viewModel.t("近期去識別化事件紀錄", "Recent Redacted Events"))
                        .font(.subheadline.weight(.semibold))
                    if viewModel.eventLog.isEmpty {
                        Text(viewModel.t("尚無事件紀錄。", "No events recorded yet."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.eventLog, id: \.id) { evt in
                            HStack {
                                StatusPill(text: evt.category.rawValue.uppercased(), tint: downloadBlue)
                                Text(evt.reason).font(.caption)
                                Spacer()
                                Text(evt.outcome.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
    }
}
