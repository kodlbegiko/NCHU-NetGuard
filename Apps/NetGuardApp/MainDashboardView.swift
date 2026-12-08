import NetGuardCore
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
                Label(section.rawValue, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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
            .navigationTitle(selectedSection.rawValue)
            .toolbar {
                ToolbarItem {
                    Button {
                        viewModel.refreshNow()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 480)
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

                GroupBox("Data Freshness & Confidence") {
                    HStack(spacing: 24) {
                        LabeledContent("Local Counters", value: quota.localFreshness.rawValue)
                        LabeledContent("Campus Provider", value: quota.providerFreshness.rawValue)
                        LabeledContent("Overall Alert", value: quota.overallAlertLevel.rawValue)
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

    // MARK: - 2. Analytics
    private var analyticsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Today (Physical Interfaces Deduplicated)") {
                HStack(spacing: 24) {
                    LabeledContent("RX", value: NetGuardViewModel.formatBytes(viewModel.physicalRxBytes))
                    LabeledContent("TX", value: NetGuardViewModel.formatBytes(viewModel.physicalTxBytes))
                    LabeledContent("Total", value: NetGuardViewModel.formatBytes(viewModel.physicalRxBytes &+ viewModel.physicalTxBytes))
                }
                .padding(6)
            }

            GroupBox("Archived Days") {
                if viewModel.archivedDays.isEmpty {
                    Text("No completed daily archives yet in this session.")
                        .foregroundStyle(.secondary)
                        .padding(6)
                } else {
                    ForEach(viewModel.archivedDays, id: \.dateKey) { day in
                        HStack {
                            Text(day.dateKey).font(.body.monospaced())
                            Spacer()
                            Text("RX \(NetGuardViewModel.formatBytes(day.physicalRxBytes)) / TX \(NetGuardViewModel.formatBytes(day.physicalTxBytes))")
                                .font(.caption.monospacedDigit())
                        }
                        .padding(.vertical, 4)
                    }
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

    // MARK: - 4. Applications
    private var applicationsSection: some View {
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
            GroupBox("Recovery & Safe Mode") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Pending Recovery Snapshot", value: viewModel.hasPendingRecoverySnapshot ? "Present (Safe Mode Recommended)" : "None")
                    if let updated = viewModel.lastUpdatedAt {
                        LabeledContent("Last Sample", value: updated.formatted(date: .abbreviated, time: .standard))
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
