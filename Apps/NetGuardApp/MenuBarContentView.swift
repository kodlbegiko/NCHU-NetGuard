import NetGuardCore
import SwiftUI
import TrafficEngine

struct MenuBarContentView: View {
    @Bindable var viewModel: NetGuardViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("NCHU-NetGuard", systemImage: "network.badge.shield.half.filled")
                    .font(.headline)
                Spacer()
                Text(viewModel.dryRunOnly ? "Dry-Run" : "Active")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.secondary.opacity(0.18), in: Capsule())
            }

            if let quota = viewModel.reconciledQuota {
                quotaBar(title: "Download", dimension: quota.download)
                quotaBar(title: "Upload", dimension: quota.upload)
                quotaBar(title: "Total", dimension: quota.total)

                HStack(spacing: 8) {
                    Text("Local: \(quota.localFreshness.rawValue)")
                    Text("•")
                    Text("Campus Provider: \(quota.providerFreshness.rawValue)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Divider()

            HStack {
                Text("↓ \(NetGuardViewModel.formatRate(viewModel.physicalRxRate))")
                Spacer()
                Text("↑ \(NetGuardViewModel.formatRate(viewModel.physicalTxRate))")
            }
            .font(.caption.monospacedDigit())
            .accessibilityLabel("Current physical throughput")

            Divider()

            HStack {
                Button("Open Dashboard") {
                    openWindow(id: "dashboard")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut("d")

                Spacer()

                Button("Refresh") {
                    viewModel.refreshNow()
                }
                .keyboardShortcut("r")

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    @ViewBuilder
    private func quotaBar(title: String, dimension: DimensionQuotaStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                Spacer()
                if let rem = dimension.conservativeRemainingBytes {
                    Text("\(NetGuardViewModel.formatBytes(rem)) left")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unknown")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            ProgressView(value: min(max(dimension.usageRatio ?? 0, 0), 1))
                .tint(tintColor(for: dimension.alertLevel))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) quota status: \(dimension.alertLevel.rawValue)")
    }

    private func tintColor(for level: QuotaAlertLevel) -> Color {
        switch level {
        case .normal: return .green
        case .warning70: return .yellow
        case .strongWarning85: return .orange
        case .critical95: return .red
        case .unknown: return .gray
        }
    }
}
