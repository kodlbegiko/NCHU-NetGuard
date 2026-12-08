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

    var localizedTitle: String {
        switch self {
        case .overview: return "總覽"
        case .analytics: return "歷史統計"
        case .connections: return "網卡連線"
        case .applications: return "應用程式"
        case .automation: return "自動化與設定"
        case .diagnostics: return "診斷與復原"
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

struct MainDashboardView: View {
    @Bindable var viewModel: NetGuardViewModel
    @State private var selectedSection: DashboardSection = .overview

    var body: some View {
        NavigationSplitView {
            List(DashboardSection.allCases, selection: $selectedSection) { section in
                Label(section.localizedTitle, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let banner = viewModel.statusBannerMessage {
                        HStack {
                            Image(systemName: "info.circle")
                            Text(banner).font(.caption)
                            Spacer()
                            Button("關閉") { viewModel.statusBannerMessage = nil }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                        .padding(8)
                        .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    switch selectedSection {
                    case .overview:
                        overviewSection
                    case .analytics:
                        analyticsSection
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
                .padding(20)
            }
            .navigationTitle(selectedSection.localizedTitle)
            .toolbar {
                ToolbarItemGroup {
                    Button {
                        viewModel.refreshNow()
                        Task { await viewModel.loadHistoryAndRefreshProviders() }
                    } label: {
                        Label("重新整理", systemImage: "arrow.clockwise")
                    }
                    Button {
                        NSApp.terminate(nil)
                    } label: {
                        Label("退出", systemImage: "power")
                    }
                    .help("退出 NCHU-NetGuard")
                }
            }
        }
        .frame(minWidth: 740, minHeight: 500)
        .onAppear {
            if let target = DashboardSection(rawValue: viewModel.requestedDashboardTab) {
                selectedSection = target
            }
        }
        .onChange(of: viewModel.requestedDashboardTab) { _, newValue in
            if let target = DashboardSection(rawValue: newValue) {
                selectedSection = target
            }
        }
    }

    // MARK: - 1. Overview
    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(viewModel.quotaProfile.name)
                .font(.title3.weight(.semibold))

            if let quota = viewModel.reconciledQuota {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        quotaCard(title: "Download Budget", dimension: quota.download)
                        quotaCard(title: "Upload Budget", dimension: quota.upload)
                        quotaCard(title: "Total Budget", dimension: quota.total)
                    }
                }

                GroupBox("Forecast & Anomaly Detection (Local Statistics)") {
                    VStack(alignment: .leading, spacing: 6) {
                        if let fc = viewModel.forecast {
                            if let secs = fc.estimatedSecondsToQuota {
                                LabeledContent("Estimated Depletion", value: String(format: "%.1f min (%@)", secs / 60.0, fc.confidence.rawValue))
                            } else {
                                LabeledContent("Estimated Depletion", value: "Unknown (\(fc.reason))")
                            }
                        }
                        if let an = viewModel.anomaly {
                            LabeledContent("Traffic Anomaly", value: an.isAnomaly ? "Spike Detected (\(an.reason))" : "Normal (\(an.reason))")
                        }
                    }
                    .padding(6)
                }

                GroupBox("Data Freshness & Campus Status") {
                    HStack(spacing: 24) {
                        LabeledContent("Local Counters", value: quota.localFreshness.rawValue)
                        LabeledContent("Campus Provider", value: quota.providerFreshness.rawValue)
                        LabeledContent("Blocklist", value: viewModel.blockStatus.map { $0.freshness == .fresh ? ($0.isBlocked ? "BLOCKED" : "Not Listed") : "Unknown" } ?? "Unknown")
                    }
                    .padding(6)
                }
            }
        }
    }

    private func quotaCard(title: String, dimension: DimensionQuotaStatus) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Used: \(NetGuardViewModel.formatBytes(dimension.localUsedBytes))")
                    .font(.headline.monospacedDigit())
                if let rem = dimension.conservativeRemainingBytes {
                    Text("Remaining: \(NetGuardViewModel.formatBytes(rem))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Remaining: Unknown")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                ProgressView(value: min(max(dimension.usageRatio ?? 0, 0), 1))
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 2. Analytics (Swift Charts + SQLite History)
    private var analyticsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Daily Physical Traffic Trend (SQLite)") {
                if viewModel.dailyHistoryRows.isEmpty {
                    Text("No persisted SQLite traffic rows yet.")
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    Chart(viewModel.dailyHistoryRows, id: \.dateKey) { row in
                        BarMark(
                            x: .value("Date", String(row.dateKey.suffix(5))),
                            y: .value("MiB", Double(row.totalBytes) / 1_048_576.0)
                        )
                        .foregroundStyle(.blue.gradient)
                    }
                    .frame(height: 190)
                    .padding(8)
                    .accessibilityLabel("Daily traffic bar chart in mebibytes")
                }
            }

            HStack {
                Text("Today RX: \(NetGuardViewModel.formatBytes(viewModel.physicalRxBytes)) • TX: \(NetGuardViewModel.formatBytes(viewModel.physicalTxBytes))")
                    .font(.caption.monospacedDigit())
                Spacer()
                Button("Copy 365-day CSV") {
                    Task { await viewModel.copyCSVToClipboard() }
                }
            }
        }
    }

    // MARK: - 3. Connections
    private var connectionsSection: some View {
        GroupBox("Per-Interface 64-bit Counters (VPN & Virtual Deduplicated)") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(viewModel.interfaceSummaries, id: \.interfaceName) { item in
                    HStack {
                        Text(item.interfaceName)
                            .font(.body.monospaced().weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        Text(item.kind.rawValue)
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(item.kind.isCountedInPhysicalTotal ? Color.blue.opacity(0.18) : Color.secondary.opacity(0.15), in: Capsule())
                        Spacer()
                        Text("RX \(NetGuardViewModel.formatBytes(item.rxBytes))  TX \(NetGuardViewModel.formatBytes(item.txBytes))")
                            .font(.caption.monospacedDigit())
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(6)
        }
    }

    // MARK: - 4. Applications (AppMonitor + ProtectedWorkflow)
    private var applicationsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Top Application Traffic (nettop Attribution)") {
                VStack(alignment: .leading, spacing: 8) {
                    if let summary = viewModel.appTrafficSummary, !summary.topApps.isEmpty {
                        ForEach(summary.topApps, id: \.appName) { app in
                            HStack {
                                Text(app.appName).font(.body.weight(.medium))
                                Text(app.confidence.rawValue)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.secondary.opacity(0.15), in: Capsule())
                                Spacer()
                                Text(NetGuardViewModel.formatBytes(app.totalBytes))
                                    .font(.caption.monospacedDigit())
                            }
                        }
                        Divider()
                        HStack {
                            Text("Unattributed Traffic Bucket")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(NetGuardViewModel.formatBytes(summary.unattributedBytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("No app traffic sample yet. Click Refresh to sample nettop.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(6)
            }

            GroupBox("Protected Workflows (Opt-In)") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(viewModel.protectedWorkflows, id: \.id) { wf in
                        Toggle(isOn: Binding(
                            get: { wf.optIn },
                            set: { _ in viewModel.toggleWorkflow(id: wf.id) }
                        )) {
                            VStack(alignment: .leading) {
                                Text(wf.name)
                                Text("Keywords: \(wf.matchKeywords.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(6)
            }
        }
    }

    // MARK: - 5. Automation
    private var automationSection: some View {
        GroupBox("Automation & Safety Controls (All Mutations Default Off)") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Dry-Run Mode (observe only, never mutate network)", isOn: $viewModel.dryRunOnly)
                Divider()
                Toggle("Auto Wi-Fi Failover on Quota Exhaustion", isOn: $viewModel.autoFailoverEnabled)
                Toggle("Dual-Interface Split Routing", isOn: $viewModel.splitRoutingEnabled)
                Toggle("Lid / Idle Traffic Guard", isOn: $viewModel.lidGuardEnabled)
                Toggle("P2P Graceful Terminate Guard (no SIGKILL)", isOn: $viewModel.p2pAutoTerminateEnabled)
            }
            .padding(6)
        }
    }

    // MARK: - 6. Diagnostics
    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Live Diagnostics") {
                VStack(alignment: .leading, spacing: 8) {
                    if let report = viewModel.diagnosticsReport {
                        ForEach(report.issues, id: \.code) { issue in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(issue.code).font(.caption.monospaced().bold())
                                    Text(issue.severity.rawValue.uppercased())
                                        .font(.caption2)
                                        .foregroundStyle(issue.severity == .error ? .red : (issue.severity == .warning ? .orange : .green))
                                }
                                Text(issue.summary).font(.caption)
                                Text("Remediation: \(issue.remediation)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Copy Redacted Diagnostics JSON") {
                            viewModel.copyRedactedDiagnosticsToClipboard()
                        }
                    }
                }
                .padding(6)
            }

            GroupBox("Recent Redacted Events") {
                if viewModel.eventLog.isEmpty {
                    Text("No events recorded yet.")
                        .foregroundStyle(.secondary)
                        .padding(6)
                } else {
                    ForEach(viewModel.eventLog, id: \.id) { evt in
                        HStack {
                            Text(evt.category.rawValue.uppercased())
                                .font(.caption2.monospaced())
                            Text(evt.reason)
                                .font(.caption)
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
