import Charts
import NetGuardCore
import SwiftUI
import TrafficEngine

struct MenuBarContentView: View {
    @Bindable var viewModel: NetGuardViewModel
    var onOpenDashboard: ((String) -> Void)?
    @State private var isNetworkCardExpanded: Bool = false

    private let downloadBlue = Color(red: 0.14, green: 0.62, blue: 1.0)
    private let uploadMagenta = Color(red: 0.88, green: 0.28, blue: 0.96)
    private let cardFill = Color.black.opacity(0.24)
    private let cardStroke = Color.white.opacity(0.10)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            networkClassificationCard
            dailyUsageCard
            realtimeTrafficCard
            bottomActionBar
        }
        .padding(14)
        .frame(width: 368)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { viewModel.beginUISurface() }
        .onDisappear { viewModel.endUISurface() }
    }

    // MARK: - Header
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(downloadBlue.opacity(0.18))
                        .frame(width: 36, height: 36)
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(downloadBlue)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("NetGuard")
                        .font(.system(size: 16, weight: .bold))
                    Text(viewModel.selectedProfileChoice.title(for: viewModel.language))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    viewModel.refreshNow()
                    Task { await viewModel.loadHistoryAndRefreshProviders() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 30)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(viewModel.t("重新整理流量與校方狀態", "Refresh traffic and campus status"))
                .accessibilityLabel(viewModel.t("重新整理", "Refresh"))
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(headerNoticeText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var headerNoticeText: String {
        if viewModel.selectedProfileChoice == .unclassified {
            return viewModel.t("網路歸屬未確認，暫不判定剩餘配額。", "Network unclassified; quota not evaluated yet.")
        }
        let providerLabel: String = {
            guard let q = viewModel.reconciledQuota else {
                return viewModel.t("校方資料未知（僅本機估計）", "Campus unknown (local estimate)")
            }
            if q.providerFreshness == .fresh && q.providerListingState == .exact {
                return viewModel.t("校方榜單有此 IP", "IP listed by campus")
            }
            if q.providerFreshness == .fresh && q.providerListingState == .notListed {
                return viewModel.t("校方未上榜（非 0 GB，僅本機估計）", "Not on Top 1000 (local est.)")
            }
            return viewModel.t("校方資料未知（僅本機估計）", "Campus unknown (local estimate)")
        }()
        let modeLabel = viewModel.executionModeLabel
        return "\(modeLabel) • \(providerLabel)"
    }

    // MARK: - Card 1: 網路名稱與分類
    private var networkClassificationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isNetworkCardExpanded.toggle()
                }
            } label: {
                HStack {
                    Image(systemName: isNetworkCardExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(viewModel.t("網路名稱與分類", "Network & Classification"))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(isNetworkCardExpanded ? viewModel.t("完成", "Done") : viewModel.t("編輯", "Edit"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isNetworkCardExpanded {
                Divider().overlay(Color.white.opacity(0.08))
                Picker(viewModel.t("查看帳本", "View ledger"), selection: $viewModel.selectedProfileChoice) {
                    ForEach(NetworkProfileChoice.allCases) { choice in
                        Text(choice.title(for: viewModel.language)).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(viewModel.t("目前偵測：", "Detected: ") + viewModel.detectedProfileChoice.title(for: viewModel.language))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button(viewModel.t("跟隨目前網路", "Follow current network")) {
                    viewModel.followDetectedLedger()
                }
                .buttonStyle(.borderless)

                Button(viewModel.t("允許辨識目前 Wi-Fi", "Allow Wi-Fi identification")) {
                    viewModel.requestWiFiIdentityAccess()
                }
                .buttonStyle(.borderless)
                if let note = viewModel.wifiIdentityPermissionMessage {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }

                let activePhysical = viewModel.interfaceSummaries.filter { $0.kind.isCountedInPhysicalTotal && ($0.rxBytes > 0 || $0.txBytes > 0) }
                if !activePhysical.isEmpty {
                    Text(viewModel.t("活躍實體網卡：", "Active Physical NICs: ") + activePhysical.map(\.interfaceName).joined(separator: ", "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(cardStroke, lineWidth: 1)
        )
    }

    // MARK: - Card 2: 今日全部網路用量（本機觀測）
    private var dailyUsageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(viewModel.t("今日已記錄用量（全部網路）", "Today's Recorded Usage (All Networks)"))
                .font(.subheadline.weight(.semibold))

            HStack(alignment: .firstTextBaseline, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.t("下載合計", "Download"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(NetGuardViewModel.formatBytes(viewModel.physicalRxBytes))
                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(downloadBlue)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.t("上傳合計", "Upload"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(NetGuardViewModel.formatBytes(viewModel.physicalTxBytes))
                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(uploadMagenta)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let quota = viewModel.reconciledQuota,
               let dlRem = quota.download.conservativeRemainingBytes,
               let ulRem = quota.upload.conservativeRemainingBytes {
                VStack(spacing: 6) {
                    ProgressView(value: min(max(quota.download.usageRatio ?? 0, 0), 1))
                        .tint(downloadBlue)
                    HStack {
                        let dlPrefix = quota.download.isLowerBoundEstimate ? "≤ " : ""
                        let ulPrefix = quota.upload.isLowerBoundEstimate ? "≤ " : ""
                        Text("\(viewModel.t("下載剩餘", "DL Left")) \(dlPrefix)\(NetGuardViewModel.formatBytes(dlRem))")
                        Spacer()
                        Text("\(viewModel.t("上傳剩餘", "UL Left")) \(ulPrefix)\(NetGuardViewModel.formatBytes(ulRem))")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } else if viewModel.selectedProfileChoice == .unclassified ||
                        viewModel.reconciledQuota == nil || viewModel.reconciledQuota?.overallAlertLevel == .unknown {
                Text(viewModel.t("網路歸屬或配額狀態尚未確認，暫不判定剩餘配額。", "Network or quota status unconfirmed; remaining budget not evaluated."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(viewModel.t("包含今日實體網卡去重觀測（已排除 VPN/虛擬介面）；目前未套用配額上限。", "Deduplicated physical NIC totals (VPN/virtual excluded); no quota cap applied."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(cardStroke, lineWidth: 1)
        )
    }

    // MARK: - Card 3: 即時流量 + 近 60 秒雙線趨勢圖
    private var realtimeTrafficCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(viewModel.t("即時流量", "Live Traffic"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let ping = viewModel.pingLatencyMs {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(ping < 40 ? Color.green : (ping < 120 ? Color.orange : Color.red))
                            .frame(width: 6, height: 6)
                        Text(String(format: "%.1f ms", ping))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
            }

            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(viewModel.t("下載", "Download"), systemImage: "arrow.down")
                        .font(.caption)
                        .foregroundStyle(downloadBlue)
                    Text(viewModel.isLiveRateUnavailable ? viewModel.t("暫無資料", "N/A") : NetGuardViewModel.formatBitsPerSec(viewModel.physicalRxRate))
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 3) {
                    Label(viewModel.t("上傳", "Upload"), systemImage: "arrow.up")
                        .font(.caption)
                        .foregroundStyle(uploadMagenta)
                    Text(viewModel.isLiveRateUnavailable ? viewModel.t("暫無資料", "N/A") : NetGuardViewModel.formatBitsPerSec(viewModel.physicalTxRate))
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text(viewModel.t("目前網卡・即時趨勢", "Active NIC • Live Trend"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(viewModel.t("峰值", "Peak")) \(NetGuardViewModel.formatBitsPerSec(viewModel.peakRateBytesPerSec))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Chart {
                ForEach(viewModel.liveTrendPoints) { pt in
                    AreaMark(
                        x: .value("T", pt.id),
                        y: .value("DL", pt.rxBytesPerSec * 8.0 / 1000.0)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [downloadBlue.opacity(0.28), downloadBlue.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .interpolationMethod(.catmullRom)

                    LineMark(
                        x: .value("T", pt.id),
                        y: .value("DL", pt.rxBytesPerSec * 8.0 / 1000.0),
                        series: .value("Series", "Download")
                    )
                    .foregroundStyle(downloadBlue)
                    .lineStyle(StrokeStyle(lineWidth: 2.0))
                    .interpolationMethod(.catmullRom)

                    LineMark(
                        x: .value("T", pt.id),
                        y: .value("UL", pt.txBytesPerSec * 8.0 / 1000.0),
                        series: .value("Series", "Upload")
                    )
                    .foregroundStyle(uploadMagenta)
                    .lineStyle(StrokeStyle(lineWidth: 2.0, dash: [4, 3]))
                    .interpolationMethod(.catmullRom)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .frame(height: 82)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityLabel("近 60 秒即時下載與上傳趨勢圖")

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Rectangle().fill(downloadBlue).frame(width: 10, height: 2)
                    Text(viewModel.t("下載（實線）", "Download (Solid)")).foregroundStyle(downloadBlue)
                }
                HStack(spacing: 4) {
                    Rectangle().fill(uploadMagenta).frame(width: 10, height: 2)
                    Text(viewModel.t("上傳（虛線）", "Upload (Dashed)")).foregroundStyle(uploadMagenta)
                }
                Spacer()
                Text(viewModel.t("近 60 秒", "Last 60s")).foregroundStyle(.secondary)
            }
            .font(.caption2)
        }
        .padding(14)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(cardStroke, lineWidth: 1)
        )
    }

    // MARK: - Bottom 3-Button Action Bar
    private var bottomActionBar: some View {
        HStack(spacing: 8) {
            bottomBarButton(title: viewModel.t("歷史", "History"), systemImage: "chart.bar.xaxis") {
                openDashboard(tab: "Analytics")
            }
            bottomBarButton(title: viewModel.t("管理中心", "Dashboard"), systemImage: "square.grid.2x2") {
                openDashboard(tab: "Overview")
            }
            bottomBarButton(title: viewModel.t("設定", "Settings"), systemImage: "gearshape") {
                openDashboard(tab: "Automation")
            }
        }
    }

    private func bottomBarButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(cardStroke, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openDashboard(tab: String) {
        viewModel.requestedDashboardTab = tab
        onOpenDashboard?(tab)
    }
}
