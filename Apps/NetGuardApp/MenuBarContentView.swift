import Charts
import NetGuardCore
import SwiftUI
import TrafficEngine

struct MenuBarContentView: View {
    @Bindable var viewModel: NetGuardViewModel
    @Environment(\.openWindow) private var openWindow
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
                    Text(viewModel.selectedProfileChoice.rawValue)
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
                .help("重新整理流量與校方狀態")
                .accessibilityLabel("重新整理")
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
            return "網路歸屬未確認，暫不判定剩餘配額。"
        }
        let providerLabel = viewModel.reconciledQuota?.providerFreshness == .fresh ? "校方資料已同步" : "校方資料未知（僅本機估計）"
        let modeLabel = viewModel.dryRunOnly ? "Dry-Run 觀察模式" : "自動防護啟用"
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
                    Text("網路名稱與分類")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(isNetworkCardExpanded ? "完成" : "編輯")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isNetworkCardExpanded {
                Divider().overlay(Color.white.opacity(0.08))
                Picker("網路分類", selection: $viewModel.selectedProfileChoice) {
                    ForEach(NetworkProfileChoice.allCases) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)

                let activePhysical = viewModel.interfaceSummaries.filter { $0.kind.isCountedInPhysicalTotal && ($0.rxBytes > 0 || $0.txBytes > 0) }
                if !activePhysical.isEmpty {
                    Text("活躍實體網卡：" + activePhysical.map(\.interfaceName).joined(separator: "、"))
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
            Text("今日全部網路用量（本機觀測）")
                .font(.subheadline.weight(.semibold))

            HStack(alignment: .firstTextBaseline, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("下載合計")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(NetGuardViewModel.formatBytes(viewModel.physicalRxBytes))
                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(downloadBlue)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text("上傳合計")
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
                        Text("下載剩餘 \(NetGuardViewModel.formatBytes(dlRem))")
                        Spacer()
                        Text("上傳剩餘 \(NetGuardViewModel.formatBytes(ulRem))")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } else {
                Text("包含今日實體網卡去重觀測（已排除 VPN/虛擬介面）；目前未套用配額上限。")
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
                Text("即時流量")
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
                    Label("下載", systemImage: "arrow.down")
                        .font(.caption)
                        .foregroundStyle(downloadBlue)
                    Text(NetGuardViewModel.formatBitsPerSec(viewModel.physicalRxRate))
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 3) {
                    Label("上傳", systemImage: "arrow.up")
                        .font(.caption)
                        .foregroundStyle(uploadMagenta)
                    Text(NetGuardViewModel.formatBitsPerSec(viewModel.physicalTxRate))
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text("目前網卡・即時趨勢")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("峰值 \(NetGuardViewModel.formatBitsPerSec(viewModel.peakRateBytesPerSec))")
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
                    Text("下載（實線）").foregroundStyle(downloadBlue)
                }
                HStack(spacing: 4) {
                    Rectangle().fill(uploadMagenta).frame(width: 10, height: 2)
                    Text("上傳（虛線）").foregroundStyle(uploadMagenta)
                }
                Spacer()
                Text("近 60 秒").foregroundStyle(.secondary)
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
            bottomBarButton(title: "歷史", systemImage: "chart.bar.xaxis") {
                openDashboard(tab: "Analytics")
            }
            bottomBarButton(title: "管理中心", systemImage: "square.grid.2x2") {
                openDashboard(tab: "Overview")
            }
            bottomBarButton(title: "設定", systemImage: "gearshape") {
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
        openWindow(id: "dashboard")
        NSApp.activate(ignoringOtherApps: true)
    }
}
