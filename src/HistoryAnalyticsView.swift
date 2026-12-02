#if SWIFT_PACKAGE
import NetGuardCore
#endif
import SwiftUI
import UniformTypeIdentifiers
import Foundation

struct HistoryCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let data: Data
    init(csv: String) { data = Data(csv.utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct HistoryAnalyticsView: View {
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    let records: [HistoryDay]
    let scopedRecords: [NetworkScope: [HistoryDay]]
    let today: String
    @State private var scope: NetworkScope? = nil
    let storageHealthy: Bool
    @State private var days = 7
    @State private var exporting = false
    @State private var document: HistoryCSVDocument?
    @State private var exportMessage = ""

    private var report: HistoryPeriod? {
        try? HistoryAnalytics.period(endingBefore: today, days: days, records: scope.map { scopedRecords[$0] ?? [] } ?? records)
    }
    private func gib(_ bytes: Double) -> String {
        String(format: "%.2f GiB", bytes / 1_073_741_824)
    }

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.height >= 490 && geometry.size.width >= 720 {
                workspace(compact: false)
            } else {
                ScrollView { workspace(compact: true) }
            }
        }
        .frame(minWidth: 0, minHeight: 0)
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .commaSeparatedText, defaultFilename: "NetGuard-history") { result in
            switch result {
            case .success: exportMessage = "匯出完成"
            case .failure: exportMessage = "匯出未完成；本機紀錄未變更"
            }
        }
    }

    private func workspace(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("歷史流量").font(.system(size: 20, weight: .semibold))
                    Text("本機統計・台灣日期・已結束的日期").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if let report {
                        document = HistoryCSVDocument(csv: report.csv(scope: scope))
                        exporting = true
                    }
                } label: {
                    Label("匯出 CSV", systemImage: "square.and.arrow.up")
                }
                .disabled(report == nil || !storageHealthy)
            }
            ViewThatFits(in: .horizontal) {
                HStack { scopePicker; periodPicker }
                VStack(alignment: .leading, spacing: 6) { scopePicker; periodPicker }
            }
            if scope != nil {
                Text("僅顯示新版有分類的非零觀測；未出現的日期不代表零流量。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !storageHealthy {
                Text("資料庫或舊資料匯入異常；目前紀錄可能不完整，暫停匯出。")
                    .foregroundStyle(.secondary)
            }
            if let report {
                let recorded = report.rows.compactMap(\.record)
                let directional = recorded.filter { $0.download != nil && $0.upload != nil }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0)), count: compact ? 2 : 5), alignment: .leading, spacing: 8) {
                    stat("已記錄總量", recorded.isEmpty ? "無紀錄" : gib(recorded.reduce(0.0) { $0 + Double($1.total) }))
                    stat("有紀錄日平均", report.averageBytes.map(gib) ?? "無紀錄")
                    stat("有紀錄日", "\(report.recordedDays) / \(days)")
                    stat("可分類下載", directional.isEmpty ? "無紀錄" : gib(directional.reduce(0.0) { $0 + Double($1.download ?? 0) }), tint: palette.download)
                    stat("可分類上傳", directional.isEmpty ? "無紀錄" : gib(directional.reduce(0.0) { $0 + Double($1.upload ?? 0) }), tint: palette.upload)
                }
                Text("方向已分類 \(directional.count)／\(recorded.count) 個有紀錄日；未分類總量不計入上下行。")
                    .font(.caption2).foregroundStyle(.secondary)
                HistoryTrafficChart(period: report, chartHeight: compact ? 48 : 54)
                Text("無紀錄不等於零流量；歷史資料可能有採樣缺口，不代表校方計費用量。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("日期").frame(maxWidth: .infinity, alignment: .leading)
                    Text("下載").frame(width: 100, alignment: .trailing)
                    Text("上傳").frame(width: 100, alignment: .trailing)
                    Text("合計").frame(width: 100, alignment: .trailing)
                }.font(.caption).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(report.rows.reversed()) { row in
                            HStack {
                                Text(row.day).frame(maxWidth: .infinity, alignment: .leading)
                                Text(row.record?.download.map { gib(Double($0)) } ?? "—")
                                    .frame(width: 100, alignment: .trailing).foregroundStyle(palette.download)
                                Text(row.record?.upload.map { gib(Double($0)) } ?? "—")
                                    .frame(width: 100, alignment: .trailing).foregroundStyle(palette.upload)
                                Text(row.record.map { gib(Double($0.total)) } ?? "無紀錄").frame(width: 100, alignment: .trailing)
                            }.font(.caption.monospacedDigit()).padding(.vertical, 6)
                            Divider()
                        }
                    }
                }.frame(minHeight: 65, idealHeight: compact ? 160 : nil, maxHeight: compact ? 180 : .infinity)
            } else {
                Text("歷史資料無法驗證。").foregroundStyle(.secondary)
            }
            if !exportMessage.isEmpty {
                Text(exportMessage).font(.caption)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var scopePicker: some View {
        Picker("網路類型", selection: $scope) {
            Text("全部紀錄（含舊資料）").tag(nil as NetworkScope?)
            Text("宿網").tag(Optional(NetworkScope.dorm))
            Text("校園 Wi-Fi").tag(Optional(NetworkScope.campusWifi))
            Text("外部網路").tag(Optional(NetworkScope.external))
            Text("未分類").tag(Optional(NetworkScope.unknown))
        }
    }
    private var periodPicker: some View {
        Picker("期間", selection: $days) {
            Text("7 天").tag(7); Text("30 天").tag(30); Text("90 天").tag(90)
        }.pickerStyle(.segmented)
    }
    private func stat(_ title: String, _ value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.65).help(value)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Native SwiftUI stacked bars. Missing, zero and unknown directions are
/// distinguished by symbols and accompanying accessible text.
struct HistoryTrafficChart: View {
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    let period: HistoryPeriod
    var chartHeight: CGFloat = 64
    @State private var selectedDay: String?
    private var maximum: Double { max(1, Double(period.rows.compactMap { $0.record?.total }.max() ?? 0)) }

    private func barHeight(_ bytes: UInt64) -> CGFloat {
        CGFloat(Double(bytes) / maximum) * chartHeight
    }

    private func description(_ row: HistoryPeriodDay) -> String {
        guard let record = row.record else { return row.day + "，無紀錄" }
        if let dl = record.download, let ul = record.upload {
            return row.day + "，下載 \(dl) bytes，上傳 \(ul) bytes"
        }
        return row.day + "，總量 \(record.total) bytes，上下傳未分類"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("每日流量").font(.subheadline.weight(.medium))
                Spacer()
                if let peak = period.rows.compactMap({ $0.record?.total }).max() {
                    Text(String(format: "最高 %.2f GiB", Double(peak) / 1_073_741_824))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("無紀錄").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .center, spacing: period.rows.count > 30 ? 1 : 3) {
                ForEach(period.rows) { row in
                    Button {
                        selectedDay = selectedDay == row.day ? nil : row.day
                    } label: {
                        VStack(spacing: 1) {
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                if let record = row.record {
                                    if let ul = record.upload {
                                        Rectangle().fill(palette.upload).frame(height: barHeight(ul))
                                    } else if record.total > 0 {
                                        Rectangle().fill(Color.orange.opacity(0.75)).frame(height: barHeight(record.total))
                                    }
                                }
                            }.frame(height: chartHeight)
                            Rectangle().fill(Color.secondary.opacity(0.35)).frame(height: 1)
                            VStack(spacing: 0) {
                                if let record = row.record {
                                    if record.total == 0 {
                                        Capsule().strokeBorder(record.download == nil ? Color.orange : Color.secondary, lineWidth: 1).frame(height: 4)
                                    } else if let dl = record.download {
                                        Rectangle().fill(palette.download).frame(height: barHeight(dl))
                                    }
                                } else {
                                    Rectangle().fill(Color.secondary.opacity(0.35)).frame(height: 2)
                                }
                                Spacer(minLength: 0)
                            }.frame(height: chartHeight)
                        }
                        .frame(maxWidth: .infinity)
                        .background(selectedDay == row.day ? Color.primary.opacity(0.09) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(description(row))
                    .help(description(row))
                }
            }
            if let selectedDay, let row = period.rows.first(where: { $0.day == selectedDay }) {
                Text(description(row)).font(.caption).monospacedDigit()
            }
            HStack {
                Text(period.rows.first?.day ?? "")
                Spacer()
                Text(period.rows.last?.day ?? "")
            }
            .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 9) {
                Label("下載", systemImage: "square.fill").foregroundStyle(palette.download)
                Label("上傳", systemImage: "square.fill").foregroundStyle(palette.upload)
                Label("未分類", systemImage: "square.fill").foregroundStyle(Color.orange)
                Label("無紀錄", systemImage: "minus")
                Label("零", systemImage: "capsule")
            }.font(.caption2)
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
