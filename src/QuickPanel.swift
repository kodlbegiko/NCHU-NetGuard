#if SWIFT_PACKAGE
import NetGuardCore
#endif
import SwiftUI
import AppKit
import Foundation

final class QuickPanelModel: ObservableObject {
    @Published var state = QuickPanelState.initial
}

// Presentation only: the existing state projection owns all quota eligibility,
// counter validation, freshness and sampling. No new observation is triggered.
private enum QuickPanelStyle {
    static let width: CGFloat = 380
    static let inset: CGFloat = 16
    static let spacing: CGFloat = 10
    static let radius: CGFloat = 12
    static let download = Color.blue
    static let upload = Color.purple
}

private struct PanelSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: QuickPanelStyle.radius))
            .overlay {
                RoundedRectangle(cornerRadius: QuickPanelStyle.radius)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct QuickPanel: View {
    @ObservedObject var model: QuickPanelModel
    let refresh: () -> Void
    let toggleFocus: () -> Void
    let toggleAlerts: () -> Void
    let openHistory: () -> Void
    let openSettings: () -> Void
    let openManagement: () -> Void
    let openAdvanced: () -> Void
    var embedded = false
    @State private var showDetails = false

    private var state: QuickPanelState { model.state }
    private func gib(_ bytes: UInt64) -> String {
        String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)
    }

    // Preserve the host's chosen rate units and missing-data wording. Only
    // separate the existing, explicitly labelled directional values for layout.
    private var directionalSpeed: (download: String, upload: String)? {
        guard state.speedText.hasPrefix("↓ "),
              let split = state.speedText.range(of: "↑") else { return nil }
        let download = state.speedText[..<split.lowerBound]
            .dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        let upload = state.speedText[split.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !download.isEmpty, !upload.isEmpty else { return nil }
        return (download, upload)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: QuickPanelStyle.spacing) {
                    header
                    quotaCard
                    trafficCard
                    focusCard
                    details
                }
                .padding(QuickPanelStyle.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !embedded {
                Divider()
                navigation
                    .padding(.horizontal, QuickPanelStyle.inset)
                    .padding(.vertical, 9)
                    .background(.bar)
            }
        }
        .frame(width: embedded ? nil : QuickPanelStyle.width)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("NetGuard").font(.headline)
                    Text(state.networkName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.bordered)
                .help("重新整理")
                .accessibilityLabel("重新整理網路狀態")
                .accessibilityHint("重新取得本機觀測資料，不修改網路設定")
            }
            // Diagnostic text is authoritative for this view; never infer
            // connectivity or a healthy state from the network's display name.
            Label {
                Text(state.diagnostic)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var quotaCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("今日剩餘流量（本機估計）")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let download = state.download, let upload = state.upload {
                HStack(alignment: .top, spacing: 12) {
                    budget("下載", "arrow.down", download, color: QuickPanelStyle.download)
                    Divider()
                    budget("上傳", "arrow.up", upload, color: QuickPanelStyle.upload)
                }
                .fixedSize(horizontal: false, vertical: true)
                Text("依本機設定額度計算，非校方確認餘額。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("配額未確認")
                    .font(.title3.weight(.semibold))
                Text("尚無可用的配額資料；未確認不代表不限量。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .modifier(PanelSurface())
    }

    private func budget(_ label: String, _ symbol: String, _ item: QuickPanelBudget, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label + "剩餘", systemImage: symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(gib(item.remaining))
                .font(.system(size: 25, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .accessibilityLabel(label + "本機估計剩餘 " + gib(item.remaining))
            ProgressView(value: item.fraction)
                .tint(color)
                .accessibilityLabel(label + "本機估計用量")
                .accessibilityValue(String(format: "%.0f%%", item.fraction * 100))
            Text("已用 " + gib(item.used))
                .font(.caption2).foregroundStyle(.secondary)
                .monospacedDigit()
            Text("設定額度 " + gib(item.limit))
                .font(.caption2).foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trafficCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("即時流量")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let rate = directionalSpeed {
                HStack(alignment: .top, spacing: 12) {
                    rateColumn("下載", symbol: "arrow.down", value: rate.download, color: QuickPanelStyle.download)
                    rateColumn("上傳", symbol: "arrow.up", value: rate.upload, color: QuickPanelStyle.upload)
                }
            } else {
                Text(state.speedText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("即時流量速率 " + state.speedText)
            }
            if state.throughput.count >= 2 {
                LiveThroughputChart(points: state.throughput)
            } else {
                Text("即時趨勢：等待連續採樣")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .modifier(PanelSurface())
    }

    private func rateColumn(_ label: String, symbol: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(label, systemImage: symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var focusCard: some View {
        Toggle(isOn: Binding(get: { state.focusEnabled }, set: { _ in toggleFocus() })) {
            HStack(spacing: 8) {
                Image(systemName: "moon")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("重要工作模式").font(.subheadline.weight(.medium))
                    Text(state.focusEnabled ? "已啟用 · 暫停額外探測，保留流量監控" : "暫停額外探測，保留流量監控")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .modifier(PanelSurface())
    }

    private var details: some View {
        DisclosureGroup("詳細資訊", isExpanded: $showDetails) {
            VStack(alignment: .leading, spacing: 9) {
                Text(state.forecast)
                Text(state.provider)
                Text("校方額度、計費單位及換日規則尚待確認。")
                    .foregroundStyle(.secondary)
                Toggle("本機用量提醒", isOn: Binding(get: { state.alertsEnabled }, set: { _ in toggleAlerts() }))
                    .toggleStyle(.switch)
                Text("自動網路切換與程序控制尚未開放。")
                    .foregroundStyle(.secondary)
                if !embedded { Button("返回舊版管理面板", action: openAdvanced) }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
        }
        .font(.subheadline)
    }

    private var navigation: some View {
        HStack(spacing: 6) {
            destination("歷史", symbol: "chart.bar", description: "歷史流量與匯出", action: openHistory)
            destination("管理中心", symbol: "square.grid.2x2", description: "開啟統一管理中心", action: openManagement)
            destination("設定", symbol: "gearshape", description: "設定", action: openSettings)
        }
    }

    private func destination(_ label: String, symbol: String, description: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 16))
                Text(label).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
        }
        .buttonStyle(.bordered)
        .help(description)
        .accessibilityLabel(description)
    }
}

/// Both directions share one vertical scale. No extrapolation or synthetic zeroes.
struct LiveThroughputChart: View {
    let points: [ThroughputPoint]
    private var peak: Double {
        points.map { max($0.downloadBytesPerSecond, $0.uploadBytesPerSecond) }.max() ?? 0
    }
    private func line(_ size: CGSize, upload: Bool, scale: Double) -> Path {
        var path = Path()
        guard let first = points.first, let last = points.last,
              last.uptime > first.uptime else { return path }
        let span = last.uptime - first.uptime
        for (index, point) in points.enumerated() {
            let rate = upload ? point.uploadBytesPerSecond : point.downloadBytesPerSecond
            let p = CGPoint(x: size.width * CGFloat((point.uptime - first.uptime) / span),
                            y: size.height * CGFloat(1 - rate / scale))
            if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
    var body: some View {
        // The floor prevents division by zero; the legend reports the actual peak.
        let observedPeak = peak
        let scale = max(1, observedPeak)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("目前網卡 · 即時趨勢").font(.caption.weight(.medium))
                Spacer()
                Text(String(format: "峰值 %.2f MiB/s", observedPeak / 1_048_576))
                    .font(.caption2).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            GeometryReader { geometry in
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.07))
                    Path { path in
                        for fraction in [0.25, 0.5, 0.75] {
                            let y = geometry.size.height * CGFloat(fraction)
                            path.move(to: CGPoint(x: 0, y: y))
                            path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                        }
                    }
                    .stroke(Color.secondary.opacity(0.17), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                    line(geometry.size, upload: false, scale: scale)
                        .stroke(QuickPanelStyle.download, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    line(geometry.size, upload: true, scale: scale)
                        .stroke(QuickPanelStyle.upload, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: [4, 3]))
                }
            }
            .frame(height: 72)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
            HStack {
                Label("下載（實線）", systemImage: "line.diagonal")
                    .foregroundStyle(QuickPanelStyle.download)
                Label("上傳（虛線）", systemImage: "line.diagonal")
                    .foregroundStyle(QuickPanelStyle.upload)
                Spacer(minLength: 4)
                if let first = points.first, let last = points.last {
                    Text(String(format: "近 %.0f 秒", last.uptime - first.uptime))
                        .monospacedDigit()
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}


/// Native menu-bar presentation. Input is the existing bounded, fresh window;
/// bins contain observed peaks only. Empty bins are not zero measurements.
struct MenuBarDashboard: Equatable {
    let upload: String
    let download: String
    let description: String
    let points: [ThroughputPoint]
    let warning: Bool

    private static let binCount = 16

    var bins: [(upload: Double?, download: Double?)] {
        var result = Array(repeating: (upload: Optional<Double>.none, download: Optional<Double>.none),
                           count: Self.binCount)
        guard points.count >= 2, let end = points.last?.uptime else { return result }
        for point in points {
            let age = end - point.uptime
            guard age.isFinite, age >= 0, age <= 60,
                  point.uploadBytesPerSecond.isFinite, point.downloadBytesPerSecond.isFinite,
                  point.uploadBytesPerSecond >= 0, point.downloadBytesPerSecond >= 0 else { continue }
            let index = max(0, min(Self.binCount - 1, Self.binCount - 1 - Int(age / 60 * Double(Self.binCount))))
            result[index].upload = max(result[index].upload ?? 0, point.uploadBytesPerSecond)
            result[index].download = max(result[index].download ?? 0, point.downloadBytesPerSecond)
        }
        return result
    }

    var accessibilityDescription: String {
        description + "；" + upload + "；" + download +
            (points.count >= 2 ? "；最近最多 60 秒實測速率趨勢，上方上傳、下方下載" : "；即時趨勢未量測")
    }

    func image(appearance: NSAppearance) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        let top = (warning ? "! " : "") + upload
        let bottom = download
        let fontAttributes: [NSAttributedString.Key: Any] = [.font: font]
        let textWidth = max((top as NSString).size(withAttributes: fontAttributes).width,
                            (bottom as NSString).size(withAttributes: fontAttributes).width)
        let size = NSSize(width: max(126, 48 + ceil(textWidth) + 3), height: 22)
        let samples = bins
        let maximum = samples.reduce(0.0) { max($0, max($1.upload ?? 0, $1.download ?? 0)) }
        let scale = max(1, maximum)
        let image = NSImage(size: size, flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                NSColor.labelColor.withAlphaComponent(0.30).setFill()
                NSBezierPath.fill(NSRect(x: 1, y: 10.75, width: 43, height: 0.5))
                if samples.allSatisfy({ $0.upload == nil && $0.download == nil }) {
                    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                    ("—" as NSString).draw(at: NSPoint(x: 17, y: 5), withAttributes: attrs)
                } else {
                    for (index, bin) in samples.enumerated() {
                        let x = 1 + CGFloat(index) * 2.7
                        if let rate = bin.upload {
                            let height = CGFloat(rate / scale) * 9
                            NSColor.systemPurple.setFill()
                            if rate == 0 {
                                NSBezierPath.fill(NSRect(x: x, y: 11.5, width: 2, height: 0.5))
                            } else {
                                NSBezierPath.fill(NSRect(x: x, y: 11.5, width: 2, height: height))
                            }
                        }
                        if let rate = bin.download {
                            let height = CGFloat(rate / scale) * 9
                            NSColor.systemBlue.setFill()
                            if rate == 0 {
                                NSBezierPath.fill(NSRect(x: x, y: 10, width: 2, height: 0.5))
                            } else {
                                NSBezierPath.fill(NSRect(x: x, y: 10.5 - height, width: 2, height: height))
                            }
                        }
                    }
                }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: NSColor.labelColor
                ]
                (top as NSString).draw(at: NSPoint(x: 48, y: 11), withAttributes: attributes)
                (bottom as NSString).draw(at: NSPoint(x: 48, y: 0), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
