#if SWIFT_PACKAGE
import NetGuardCore
#endif
import SwiftUI
import AppKit
import Foundation

enum BarComponent: String, CaseIterable, Identifiable {
    case graph, capacity, speed, status, icon, network
    var id: String { rawValue }
    var title: String {
        switch self {
        case .graph: return "即時圖表 / Graph"
        case .capacity: return "雙向容量 / Capacity"
        case .speed: return "雙向網速 / Speed"
        case .status: return "觀測狀態 / Status"
        case .icon: return "品牌圖示 / Icon"
        case .network: return "網路名稱 / Network name"
        }
    }
    static func decode(_ raw: String) -> [Self] {
        var seen = Set<Self>()
        let values = raw.split(separator: ",").compactMap { Self(rawValue: String($0)) }.filter { seen.insert($0).inserted }
        return values.isEmpty ? [.graph, .capacity] : values
    }
}

enum DashboardPalette: String, CaseIterable {
    case classic, ocean, warm
    var title: String {
        switch self {
        case .classic: return "藍紫"
        case .ocean: return "藍綠"
        case .warm: return "藍橙"
        }
    }
    var downloadNS: NSColor { .systemBlue }
    var uploadNS: NSColor {
        switch self {
        case .classic: return .systemPurple
        case .ocean: return .systemTeal
        case .warm: return .systemOrange
        }
    }
    var download: Color { Color(nsColor: downloadNS) }
    var upload: Color { Color(nsColor: uploadNS) }
}

enum DashboardAppearance: String, CaseIterable {
    case system, light, dark
    var title: String {
        switch self {
        case .system: return "跟隨系統"
        case .light: return "淺色"
        case .dark: return "深色"
        }
    }
    var native: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct CampusDailyUsage: Equatable {
    var dorm: DailyScopeTotals? = nil
    var campusWiFi: DailyScopeTotals? = nil
    var unclassified: DailyScopeTotals? = nil

    var hasCampusSamples: Bool { dorm != nil || campusWiFi != nil }

    static func directions(_ totals: DailyScopeTotals?) -> String {
        guard let totals else { return "未量測" }
        return "下載 " + amount(totals.received) + " · 上傳 " + amount(totals.sent)
    }

    static func amount(_ bytes: UInt64) -> String {
        bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .decimal)
    }

    static func reference(_ bytes: UInt64) -> String {
        "\(bytes / CampusReferenceQuota.bytesPerGB) GB"
    }

    static func quotaReading(used: UInt64?, limit: UInt64) -> String {
        guard let used else { return "已用與估計剩餘尚未量測" }
        return "已用 " + amount(used) + " · 估計剩 " + amount(used < limit ? limit - used : 0)
    }

    static func shouldSendDaily(day: String, lastSent: String?, now: Date) -> Bool {
        guard !day.isEmpty, lastSent.map({ day > $0 }) ?? true,
              let timeZone = TimeZone(identifier: "Asia/Taipei") else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.component(.hour, from: now) >= 21
    }

    var notificationBody: String {
        var lines = ["宿舍網路　" + Self.directions(dorm), "校園 Wi-Fi　" + Self.directions(campusWiFi)]
        if let unclassified { lines.append("未分類　" + Self.directions(unclassified)) }
        lines.append("台北時間今日 · 這台 Mac 的觀測")
        return lines.joined(separator: "\n")
    }
}

final class CampusUsageNoticeModel: ObservableObject {
    @Published var dailyEnabled = false
    @Published var busy = false
    @Published var status = ""
    @Published var connectionStatus = ""
}

struct CurrentNetworkBudget: Equatable {
    let name: String
    let limit: UInt64?
    let used: UInt64?
    let unavailable: Bool
    var observedBytesPerSecond: Double? = nil
    var monthlyProjection: MonthlyTrafficProjection? = nil

    var menuDescription: String {
        name + " · 月預算 · 估計剩餘 " + status + " · 本機估計"
    }

    var overviewSummary: String {
        let remaining = "本月預算 · 估計剩餘 " + status
        guard !unavailable, let used, let limit else { return remaining }
        return remaining + " · 已記錄 " + NetworkProfilesModel.usageGB(used) +
            "／" + NetworkProfilesModel.usageGB(limit)
    }

    var remaining: UInt64? {
        guard !unavailable, let limit, let used else { return nil }
        return used >= limit ? 0 : limit - used
    }

    var durationEstimate: String {
        if remaining == 0 { return "本月預算已用完" }
        guard let remaining, let rate = observedBytesPerSecond, rate.isFinite, rate > 0 else {
            return "近期速率不穩定或樣本不足，暫無可用時間估計"
        }
        let seconds = Double(remaining) / rate
        if seconds < 60 { return "依近期穩定速度，約可使用不到 1 分鐘" }
        if seconds >= 86_400 { return String(format: "依近期穩定速度約可使用 %.1f 天", seconds / 86_400) }
        if seconds >= 3_600 { return String(format: "依近期穩定速度約可使用 %.1f 小時", seconds / 3_600) }
        return String(format: "依近期穩定速度約可使用 %.0f 分鐘", seconds / 60)
    }

    var status: String {
        if unavailable { return "帳本暫時無法更新" }
        guard limit != nil else { return "未設定月預算" }
        guard let remaining else { return "等待此網路的用量紀錄" }
        return NetworkProfilesModel.usageGB(remaining)
    }
}

struct DashboardContext: Equatable {
    var externalDownload: UInt64? = nil
    var externalUpload: UInt64? = nil
    var interfaceName: String? = nil
    var latency: String = "未量測"
    var rateUnit = RateDisplayUnit.binaryBytes
    var aggregateUsage: DailyScopeTotals? = nil
    var networkLabel: String? = nil
    var ssid: String? = nil
    var campusUsage = CampusDailyUsage()
    var canClassifyCurrentNetwork = false
    var currentBudget: CurrentNetworkBudget? = nil
}

final class QuickPanelModel: ObservableObject {
    @Published var state = QuickPanelState.initial
    @Published var context = DashboardContext()
}

/// Presentation-only model; actions are supplied by the host. No view reads
/// CoreWLAN, requests permissions or changes classification on its own.
final class NetworkProfilesModel: ObservableObject {
    @Published var enabled = false
    @Published var wifiPermissionBlocked = false
    @Published var ssid: String?
    @Published var isEthernet = false
    @Published var onboardingConnection: Bool? = true
    @Published var alias: String?
    @Published var scope: NetworkScope = .unknown
    @Published var suggested: NetworkScope?
    @Published var canEdit = false
    @Published var canRemember = false
    @Published var contextID = UUID()
    @Published var message = "尚未啟用 Wi-Fi 名稱辨識"
    @Published var saved: [SavedNetworkProfile] = []
    @Published var matchedProfileID: String?
    @Published var usage: [String: ProfileTrafficMonth] = [:]
    @Published var ledgerMonth = ""
    @Published var ledgerUnavailable = false
    var linkAssociation: (UUID, String) -> Bool = { _, _ in false }
    var saveBudget: (String, UInt64?) -> Bool = { _, _ in false }
    @Published var historyBackupBusy = false
    @Published var historyBackupProfileID: String?
    @Published var historyBackupMessage = ""
    var exportHistoryBackup: (String) -> Void = { _ in }
    var restoreHistoryBackup: () -> Void = {}
    @Published var historyRestoreMessage = ""
    @Published var restoredHistoryProfileID: String?
    @Published var historyRestoreRevision = UUID()
    var readHistory: (String, String) throws -> ProfileTrafficMonth? = { _, _ in nil }

    var linkableProfiles: [SavedNetworkProfile] {
        guard !isEthernet, canRemember, matchedProfileID == nil, let ssid else { return [] }
        return saved.filter { $0.medium == nil && $0.ssid.utf8.elementsEqual(ssid.utf8) }
    }

    static func usageGB(_ bytes: UInt64) -> String {
        (Double(bytes) / 1_000_000_000).formatted(.number.precision(.fractionLength(3))) + " GB"
    }

    var setEnabled: (Bool) -> Void = { _ in }
    var requestPermission: () -> Void = {}
    // Return failure instead of closing an editor whose changes were rejected.
    var save: (UUID, String, NetworkScope, Bool, Bool) -> Bool = { _, _, _, _, _ in false }
    var editSaved: (SavedNetworkProfile, String, NetworkScope) -> Bool = { _, _, _ in false }
    var forget: (String) -> Bool = { _ in false }
}

/// Local draft. A collapse is a deliberate commit, not an onDisappear side
/// effect. Opening, closing an unchanged draft, and cancelling never reclassify.
struct NetworkProfileDraft {
    let contextID: UUID
    let originalName: String
    let originalCategory: NetworkScope
    let originalRemember: Bool
    var name: String
    var category: NetworkScope
    var remember: Bool

    init(model: NetworkProfilesModel) {
        contextID = model.contextID
        originalName = model.alias ?? ""
        originalCategory = model.scope
        originalRemember = model.matchedProfileID != nil && model.canRemember
        name = originalName
        category = originalCategory
        remember = originalRemember
    }

    var normalizedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var dirty: Bool { normalizedName != originalName || category != originalCategory || remember != originalRemember }

    func commit(to model: NetworkProfilesModel) -> String? {
        guard dirty else { return nil }
        guard contextID == model.contextID, model.canEdit else {
            return "網路已變更或暫無有效採樣；未儲存。請取消後重新編輯。"
        }
        guard normalizedName.isEmpty ? !remember : SavedNetworkProfile.validName(normalizedName) else {
            return "名稱無效；記住網路時須輸入有效名稱。"
        }
        guard !remember || model.canRemember else { return "目前無法記住此網路，請取消記住選項。" }
        guard model.save(contextID, normalizedName, category, remember, category != originalCategory) else {
            return "無法儲存；請確認目前連線與設定檔狀態。"
        }
        return nil
    }
}

struct NetworkProfileEditor: View {
    @ObservedObject var model: NetworkProfilesModel
    var showSaved = false
    @State private var expanded = false
    @State private var draft: NetworkProfileDraft?
    @State private var error: String?
    @State private var pendingDelete: SavedNetworkProfile?
    @State private var editingSaved: SavedNetworkProfile?
    @State private var savedName = ""
    @State private var savedCategory = NetworkScope.unknown

    private func label(_ scope: NetworkScope) -> String {
        switch scope {
        case .dorm: return "宿網（本機估計）"
        case .campusWifi: return "校園 Wi-Fi（本機估計）"
        case .external: return "外部網路"
        case .unknown: return "自動辨識／不指定"
        }
    }

    private func toggleEditor() {
        if !expanded {
            draft = NetworkProfileDraft(model: model)
            error = nil
            expanded = true
        } else {
            if let draft, let issue = draft.commit(to: model) {
                error = issue
                return
            }
            expanded = false
            draft = nil
            error = nil
        }
    }

    private func cancel() {
        draft = nil
        error = nil
        expanded = false
    }

    private func edit(_ profile: SavedNetworkProfile) {
        editingSaved = profile
        savedName = profile.alias
        savedCategory = profile.category
        error = nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: toggleEditor) {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text("網路名稱與分類").font(.subheadline.weight(.medium))
                    Spacer(minLength: 6)
                    if expanded && draft?.dirty == true {
                        Text("收合並儲存").font(.caption).foregroundStyle(.secondary)
                    } else if !expanded {
                        Text("編輯").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("網路名稱與分類")
            .accessibilityValue(expanded ? "已展開" : "已收合")
            .accessibilityHint(expanded ? "收合並儲存有效修改" : "展開編輯")
            if let id = model.matchedProfileID {
                if model.ledgerUnavailable {
                    Text("此網路的帳本目前無法更新").font(.caption).foregroundStyle(.secondary)
                } else if let usage = model.usage[id] {
                    LabeledContent("此網路本月用量", value: NetworkProfilesModel.usageGB(usage.total)).font(.caption)
                    if let budget = model.saved.first(where: { $0.id == id })?.monthlyBudgetGB,
                       let remaining = usage.remaining(monthlyGB: budget) {
                        LabeledContent("此網路本月估計剩餘", value: NetworkProfilesModel.usageGB(remaining)).font(.caption)
                    }
                } else {
                    Text("此網路本月尚無可歸屬的流量紀錄").font(.caption).foregroundStyle(.secondary)
                }
            }
            if expanded {
                if model.isEthernet {
                    Label("有線網路", systemImage: "network").font(.subheadline.weight(.medium))
                } else if let ssid = model.ssid {
                    Label(ssid, systemImage: "wifi").font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("目前分類", value: label(model.scope))
                if let suggestion = model.suggested {
                    Text("設定檔分類提示：" + label(suggestion))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.isEthernet {
                    Toggle("辨識 Wi-Fi 名稱", isOn: Binding(get: { model.enabled }, set: model.setEnabled))
                        .disabled(draft?.dirty == true)
                }
                if !model.isEthernet && model.enabled && model.ssid == nil {
                    Button("允許／重新讀取 Wi-Fi 名稱", action: model.requestPermission)
                        .disabled(draft?.dirty == true)
                    Text("macOS 可能要求定位服務授權；不讀取 GPS 座標。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(model.message).font(.caption).foregroundStyle(.secondary)
                if !model.linkableProfiles.isEmpty, let current = draft, current.contextID == model.contextID {
                    Text("確認是同一個網路後，可接回原有帳本與預算。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.linkableProfiles) { profile in
                        Button("接回「\(profile.alias)」帳本") {
                            if model.linkAssociation(current.contextID, profile.id) {
                                draft = NetworkProfileDraft(model: model)
                                error = nil
                            } else {
                                error = "無法接回帳本；請確認目前的 Wi-Fi 連線。"
                            }
                        }.disabled(current.dirty)
                    }
                }
                if model.canEdit, let current = draft, current.contextID == model.contextID {
                    HStack {
                        TextField(model.ssid ?? "自訂網路名稱（選填）", text: Binding(
                            get: { draft?.name ?? "" }, set: { draft?.name = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("自訂網路名稱")
                        if !current.name.isEmpty {
                            Button { draft?.name = ""; draft?.remember = false } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除本次自訂名稱")
                            .help("清除本次自訂名稱；已記住的名稱須另行忘記")
                        }
                    }
                    Picker("本次連線分類", selection: Binding(
                        get: { draft?.category ?? .unknown }, set: { draft?.category = $0 })) {
                        ForEach(NetworkScope.allCases, id: \.self) { Text(label($0)).tag($0) }
                    }
                    if model.canRemember {
                        Toggle("記住名稱及分類提示", isOn: Binding(
                            get: { draft?.remember ?? false }, set: { draft?.remember = $0 }))
                    }
                    Text("收合即儲存；分類只影響後續觀測，不改寫歷史。取消記住不會刪除舊設定檔。")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if draft?.contextID != model.contextID {
                    Text("連線資訊已更新；原草稿不會套用到其他網路。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("放棄草稿並重新讀取") {
                        draft = NetworkProfileDraft(model: model)
                        error = nil
                    }
                }
                HStack {
                    Button("取消", action: cancel).buttonStyle(.borderless)
                    Spacer()
                    if let id = model.matchedProfileID,
                       let profile = model.saved.first(where: { $0.id == id }) {
                        Button("忘記此網路", role: .destructive) { pendingDelete = profile }
                            .buttonStyle(.borderless)
                    }
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showSaved {
                Divider()
                Text("已記住的網路").font(.subheadline.weight(.semibold))
                if model.saved.isEmpty {
                    Text("尚無設定檔").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.saved) { profile in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.alias)
                                Text(profile.ssid + " · " + label(profile.category))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { edit(profile) } label: { Image(systemName: "pencil") }
                                .accessibilityLabel("編輯 " + profile.alias)
                                .disabled(expanded && draft?.dirty == true)
                            Button { pendingDelete = profile } label: { Image(systemName: "trash") }
                                .accessibilityLabel("忘記 " + profile.alias)
                        }
                        if editingSaved?.id == profile.id {
                            TextField("自訂名稱", text: $savedName).textFieldStyle(.roundedBorder)
                            Picker("分類提示", selection: $savedCategory) {
                                ForEach(NetworkScope.allCases, id: \.self) { Text(label($0)).tag($0) }
                            }
                            HStack {
                                Button("取消") { editingSaved = nil; error = nil }
                                Spacer()
                                Button("完成") {
                                    guard let original = editingSaved else { return }
                                    if model.editSaved(original, savedName, savedCategory) {
                                        editingSaved = nil
                                        error = nil
                                    } else { error = "設定檔已變更或無法儲存。" }
                                }
                                .disabled(!SavedNetworkProfile.validName(savedName.trimmingCharacters(in: .whitespacesAndNewlines)))
                            }
                            Text("只修改已記住的名稱及分類提示，不套用本次連線分類。")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .onChange(of: model.contextID) { _ in
            if expanded && draft?.dirty != true { draft = NetworkProfileDraft(model: model) }
        }
        .confirmationDialog("忘記此網路設定檔？", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
                Button("忘記", role: .destructive) {
                    if let pendingDelete {
                        if model.forget(pendingDelete.id) {
                            editingSaved = nil
                            cancel()
                        } else { error = "無法移除設定檔。" }
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("忘記後會移除名稱、分類與預算；本機流量紀錄仍會保留。")
            }
    }
}

// Shared visual language for desktop views. No animation, extra probes,
// external dependencies, or data transformations in these components.
enum DashboardStyle {
    static let download = Color.blue
    static let upload = Color.purple
    static let inset: CGFloat = 24
    static let spacing: CGFloat = 16
}
struct DashboardCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct DashboardMetric: View {
    let label: String
    let value: String
    var detail: String? = nil
    var tint: Color = .primary
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 28, weight: .semibold, design: .rounded))
                .monospacedDigit().foregroundStyle(tint).minimumScaleFactor(0.6).lineLimit(1)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct TrafficRankRow: View {
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    let name: String
    let total: UInt64
    let download: UInt64?
    let upload: UInt64?
    let maximum: UInt64

    var logarithmic = false
    var snapshot = false

    private func amount(_ bytes: UInt64) -> String { Self.formattedAmount(bytes) }
    static func formattedAmount(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        for (unit, divisor) in [("GiB", 1_073_741_824.0), ("MiB", 1_048_576.0), ("KiB", 1024.0)] {
            if value >= divisor { return String(format: "%.2f %@", value / divisor, unit) }
        }
        return "\(bytes) B"
    }
    private var scale: Double { Double(max(1, maximum)) }
    private var totalFraction: Double {
        logarithmic ? min(1, log1p(Double(total)) / log1p(scale)) : min(1, Double(total) / scale)
    }
    // These are hints based on the observed process name, not signed identity.
    private var identityHint: (symbol: String, explanation: String) { Self.identityHint(for: name) }
    static func identityHint(for name: String) -> (symbol: String, explanation: String) {
        let n = name.lowercased()
        switch n {
        case "mdnsresponder": return ("network", "名稱提示：DNS／Bonjour 系統服務")
        case "sharingd": return ("arrow.left.arrow.right", "名稱提示：分享與接續互通服務")
        case "netbiosd": return ("server.rack", "名稱提示：NetBIOS 網路名稱服務")
        case "cloudflarewarp", "cloudflare warp": return ("shield", "名稱提示：Cloudflare WARP 網路服務")
        default:
            if n.contains("chrome") { return ("globe", "名稱提示：Chrome／相關子程序") }
            if n.contains("safari") { return ("safari", "名稱提示：Safari／相關子程序") }
            if n.contains("chatgpt") || n.contains("codex") || n.contains("claude") {
                return ("cpu", "名稱提示：AI 工具／相關子程序")
            }
            return ("gearshape", "程序身分未確認")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: identityHint.symbol).font(.system(size: 18))
                    .frame(width: 32, height: 32)
                    .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).fixedSize(horizontal: false, vertical: true)
                    Text(identityHint.explanation).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(amount(total)).monospacedDigit()
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.12))
                    HStack(spacing: 0) {
                        if let download, let upload {
                            Rectangle().fill(palette.download)
                                .frame(width: g.size.width * CGFloat(min(1, Double(download) / scale)))
                            Rectangle().fill(palette.upload)
                                .frame(width: g.size.width * CGFloat(min(1, Double(upload) / scale)))
                        } else {
                            Rectangle().fill(Color.secondary.opacity(0.7))
                                .frame(width: g.size.width * CGFloat(totalFraction))
                        }
                    }
                }.clipShape(Capsule())
            }
            .frame(height: 7).accessibilityHidden(true)
            if let download, let upload {
                HStack {
                    Label("下載 " + amount(download), systemImage: "arrow.down").foregroundStyle(palette.download)
                    Label("上傳 " + amount(upload), systemImage: "arrow.up").foregroundStyle(palette.upload)
                }.font(.caption).monospacedDigit()
            } else {
                if !snapshot { Text("方向未分類").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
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

private struct CampusUsageCard: View {
    let usage: CampusDailyUsage
    let canClassify: Bool
    @ObservedObject var notice: CampusUsageNoticeModel
    let send: () -> Void
    let classify: (NetworkScope) -> Void
    var openDetails: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("今日宿網與校園用量").font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let openDetails { Button("查看用量", action: openDetails).buttonStyle(.borderless) }
                Button(action: send) { Image(systemName: "bell") }
                    .accessibilityLabel("發送今日用量通知")
                    .help("發送今日用量通知")
                    .disabled(notice.busy)
            }
            quotaReading("宿舍網路", scope: .dorm, totals: usage.dorm)
            Divider()
            quotaReading("校園 Wi-Fi", scope: .campusWifi, totals: usage.campusWiFi)
            if let unclassified = usage.unclassified {
                reading("未分類", totals: unclassified)
            }
            Text("本機估計 · 校方參考門檻 · 未分類流量另列")
                .font(.caption).foregroundStyle(.secondary)
            if canClassify {
                Menu("標記目前連線") {
                    Button("宿舍網路") { classify(.dorm) }
                    Button("校園 Wi-Fi") { classify(.campusWifi) }
                }
                Text("從標記後開始分類。").font(.caption).foregroundStyle(.secondary)
            }
            if !notice.status.isEmpty {
                Text(notice.status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func quotaReading(_ name: String, scope: NetworkScope, totals: DailyScopeTotals?) -> some View {
        if let quota = CampusReferenceQuota(scope: scope) {
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.caption.weight(.semibold))
                direction("下載", used: totals?.received, limit: quota.download)
                direction("上傳", used: totals?.sent, limit: quota.upload)
            }
        }
    }

    private func direction(_ name: String, used: UInt64?, limit: UInt64) -> some View {
        let values = CampusDailyUsage.quotaReading(used: used, limit: limit)
        let reference = CampusDailyUsage.reference(limit)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name + " · 參考 " + reference).foregroundStyle(.secondary)
                Spacer()
                if let used {
                    let fraction = Double(used) / Double(limit)
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                }
            }
            if let used {
                let fraction = Double(used) / Double(limit)
                let tier = LocalQuotaPolicy.tier(for: fraction)
                ProgressView(value: min(fraction, 1))
                    .tint(tier == .critical ? .red : tier == .normal ? Color.accentColor : .orange)
            }
            Text(values).monospacedDigit()
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + "，參考門檻 " + reference)
        .accessibilityValue(values)
    }

    private func reading(_ name: String, totals: DailyScopeTotals?) -> some View {
        LabeledContent(name, value: CampusDailyUsage.directions(totals))
            .font(.caption)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(CampusDailyUsage.directions(totals))
    }
}

struct CampusUsageWindowView: View {
    @ObservedObject var model: QuickPanelModel
    @ObservedObject var notice: CampusUsageNoticeModel
    let notify: () -> Void
    let configure: () -> Void
    let enableWiFiNames: () -> Void
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CampusUsageCard(usage: model.context.campusUsage, canClassify: false,
                                notice: notice, send: notify, classify: { _ in })
                    .modifier(PanelSurface())
                VStack(alignment: .leading, spacing: 8) {
                    Text("目前連線分類").font(.headline)
                    Text("如果目前的有線是宿舍網路、Wi-Fi 是校園網路，可同時標記這兩條連線。")
                        .foregroundStyle(.secondary)
                    if !notice.connectionStatus.isEmpty {
                        Text(notice.connectionStatus).font(.caption)
                    }
                    ViewThatFits {
                        HStack { actions }
                        VStack(alignment: .leading, spacing: 8) { actions }
                    }
                    Text("換網後可能需要重新標記。原有未分類流量會保留。")
                        .font(.caption).foregroundStyle(.secondary)
                }.modifier(PanelSurface())
            }.padding(16)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("標記目前有線與 Wi-Fi", action: configure).buttonStyle(.borderedProminent)
        Button("允許辨識 Wi-Fi", action: enableWiFiNames)
        Button("通知設定", action: openSettings)
    }
}

struct QuickPanel: View {
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    @ObservedObject var model: QuickPanelModel
    let refresh: () -> Void
    let toggleFocus: () -> Void
    let toggleAlerts: () -> Void
    let openHistory: () -> Void
    let openSettings: () -> Void
    let openManagement: () -> Void
    let openAdvanced: () -> Void
    var embedded = false
    var profiles: NetworkProfilesModel? = nil
    var campusNotice: CampusUsageNoticeModel? = nil
    var notifyCampusUsage: () -> Void = {}
    var classifyCampusUsage: (NetworkScope) -> Void = { _ in }
    var openCampusUsage: (() -> Void)? = nil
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
                    if let budget = model.context.currentBudget {
                        CurrentNetworkBudgetView(budget: budget).modifier(PanelSurface())
                    }
                    if let profiles {
                        NetworkProfileEditor(model: profiles).modifier(PanelSurface())
                    }
                    if let campusNotice {
                        CampusUsageCard(usage: model.context.campusUsage,
                                        canClassify: model.context.canClassifyCurrentNetwork,
                                        notice: campusNotice, send: notifyCampusUsage, classify: classifyCampusUsage,
                                        openDetails: openCampusUsage)
                            .modifier(PanelSurface())
                    }
                    if campusNotice == nil || state.download == nil { quotaCard }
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
                    Text(model.context.networkLabel ?? state.networkName)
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
            Text(state.download != nil && state.upload != nil ? "今日剩餘流量（本機估計）" :
                 model.context.aggregateUsage != nil ? "今日全部網路用量（本機觀測）" :
                 model.context.externalDownload != nil && model.context.externalUpload != nil ? "今日外部網路用量（本機觀測）" : "今日流量")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let download = state.download, let upload = state.upload {
                HStack(alignment: .top, spacing: 12) {
                    budget("下載", "arrow.down", download, color: palette.download)
                    Divider()
                    budget("上傳", "arrow.up", upload, color: palette.upload)
                }
                .fixedSize(horizontal: false, vertical: true)
                Text("依本機設定額度計算，非校方確認餘額。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let dl = model.context.externalDownload, let ul = model.context.externalUpload {
                HStack(spacing: 12) {
                    DashboardMetric(label: "下載已用", value: gib(dl), tint: palette.download)
                    DashboardMetric(label: "上傳已用", value: gib(ul), tint: palette.upload)
                }
                Text("外部網路分類累計；實際配額未確認。").font(.caption).foregroundStyle(.secondary)
            } else if let usage = model.context.aggregateUsage {
                HStack(spacing: 12) {
                    DashboardMetric(label: "下載合計", value: gib(usage.received), tint: palette.download)
                    DashboardMetric(label: "上傳合計", value: gib(usage.sent), tint: palette.upload)
                }
                Text("包含今日各網路及未分類觀測；不是目前單一網路用量。配額未確認。")
                    .font(.caption).foregroundStyle(.secondary)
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
                    rateColumn("下載", symbol: "arrow.down", value: rate.download, color: palette.download)
                    rateColumn("上傳", symbol: "arrow.up", value: rate.upload, color: palette.upload)
                }
            } else {
                Text(state.speedText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("即時流量速率 " + state.speedText)
            }
            if state.throughput.count >= 2 {
                LiveThroughputChart(points: state.throughput, rateUnit: model.context.rateUnit)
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
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    let points: [ThroughputPoint]
    var rateUnit = RateDisplayUnit.binaryBytes
    var chartHeight: CGFloat = 72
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
                Text("峰值 " + rateUnit.format(observedPeak))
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
                        .stroke(palette.download, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    line(geometry.size, upload: true, scale: scale)
                        .stroke(palette.upload, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: [4, 3]))
                }
            }
            .frame(height: chartHeight)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
            HStack {
                Label("下載（實線）", systemImage: "line.diagonal")
                    .foregroundStyle(palette.download)
                Label("上傳（虛線）", systemImage: "line.diagonal")
                    .foregroundStyle(palette.upload)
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
    var components: [BarComponent] = [.graph, .capacity]
    var speedUpload = "↑ —"
    var speedDownload = "↓ —"
    var statusText = "?"
    var english = false
    var palette = DashboardPalette.classic
    var networkName: String? = nil

    private static let binCount = 16

    /// Status changes and explicit refreshes are immediate. During idle,
    /// coalesce cosmetic graph, rate and byte-count changes into one redraw.
    func shouldRender(after previous: Self?, elapsed: TimeInterval?, periodic: Bool, busy: Bool) -> Bool {
        guard let previous else { return true }
        guard self != previous else { return false }
        guard periodic, !busy, let elapsed, elapsed >= 0, elapsed < 12 else { return true }
        return components != previous.components || palette != previous.palette || english != previous.english ||
            warning != previous.warning || statusText != previous.statusText || description != previous.description ||
            networkName != previous.networkName || (points.count >= 2) != (previous.points.count >= 2)
    }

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
        var parts = [description]
        if components.contains(.capacity) { parts += [upload, download] }
        if components.contains(.speed) { parts += [speedUpload, speedDownload] }
        if components.contains(.status) { parts.append(statusText) }
        if components.contains(.network) { parts.append(networkName ?? (english ? "Network unknown" : "網路未命名")) }
        if components.contains(.graph) {
            parts.append(points.count >= 2
                ? (english ? "Measured trend, up to 60 seconds; upload above, download below" : "最近最多 60 秒實測速率趨勢，上方上傳、下方下載")
                : (english ? "Trend unavailable" : "即時趨勢未量測"))
        }
        return parts.joined(separator: english ? "; " : "；")
    }

    func image(appearance: NSAppearance) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        let fontAttributes: [NSAttributedString.Key: Any] = [.font: font]
        let top = (warning ? "! " : "") + upload
        let fullName = networkName ?? (english ? "Unknown" : "未命名")
        let compactName = fullName.count > 14 ? String(fullName.prefix(13)) + "…" : fullName
        func pairWidth(_ a: String, _ b: String) -> CGFloat {
            max((a as NSString).size(withAttributes: fontAttributes).width,
                (b as NSString).size(withAttributes: fontAttributes).width)
        }
        func width(_ part: BarComponent) -> CGFloat {
            switch part {
            case .graph: return 46
            case .capacity: return max(77, ceil(pairWidth(top, download)) + 4)
            case .speed: return max(65, ceil(pairWidth(speedUpload, speedDownload)) + 4)
            case .status: return max(18, ceil(pairWidth(statusText, "")) + 4)
            case .icon: return 20
            case .network: return max(24, ceil(pairWidth(compactName, "")) + 4)
            }
        }
        let size = NSSize(width: max(18, components.reduce(CGFloat(0)) { $0 + width($1) + 3 }), height: 22)
        let samples = bins
        let maximum = samples.reduce(0.0) { max($0, max($1.upload ?? 0, $1.download ?? 0)) }
        let scale = max(1, maximum)
        let image = NSImage(size: size, flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
                var origin: CGFloat = 0
                for part in components {
                    switch part {
                    case .graph:
                        NSColor.labelColor.withAlphaComponent(0.30).setFill()
                        NSBezierPath.fill(NSRect(x: origin + 1, y: 10.75, width: 43, height: 0.5))
                        if samples.allSatisfy({ $0.upload == nil && $0.download == nil }) {
                            ("—" as NSString).draw(at: NSPoint(x: origin + 17, y: 5), withAttributes: attributes)
                        } else {
                            for (index, bin) in samples.enumerated() {
                                let x = origin + 1 + CGFloat(index) * 2.7
                                if let rate = bin.upload {
                                    let height = max(0.5, CGFloat(rate / scale) * 9)
                                    palette.uploadNS.setFill()
                                    NSBezierPath.fill(NSRect(x: x, y: 11.5, width: 2, height: height))
                                }
                                if let rate = bin.download {
                                    let height = max(0.5, CGFloat(rate / scale) * 9)
                                    palette.downloadNS.setFill()
                                    NSBezierPath.fill(NSRect(x: x, y: 10.5 - height, width: 2, height: height))
                                }
                            }
                        }
                    case .capacity:
                        (top as NSString).draw(at: NSPoint(x: origin, y: 11), withAttributes: attributes)
                        (download as NSString).draw(at: NSPoint(x: origin, y: 0), withAttributes: attributes)
                    case .speed:
                        (speedUpload as NSString).draw(at: NSPoint(x: origin, y: 11), withAttributes: attributes)
                        (speedDownload as NSString).draw(at: NSPoint(x: origin, y: 0), withAttributes: attributes)
                    case .status:
                        (statusText as NSString).draw(at: NSPoint(x: origin, y: 5), withAttributes: attributes)
                    case .network:
                        (compactName as NSString).draw(at: NSPoint(x: origin, y: 5), withAttributes: attributes)
                    case .icon:
                        NSColor.labelColor.setStroke()
                        let shield = NSBezierPath()
                        shield.move(to: NSPoint(x: origin + 10, y: 20))
                        shield.line(to: NSPoint(x: origin + 17, y: 17))
                        shield.line(to: NSPoint(x: origin + 17, y: 9))
                        shield.line(to: NSPoint(x: origin + 10, y: 2))
                        shield.line(to: NSPoint(x: origin + 3, y: 9))
                        shield.line(to: NSPoint(x: origin + 3, y: 17))
                        shield.close()
                        shield.lineWidth = 1.4
                        shield.stroke()
                        let pulse = NSBezierPath()
                        pulse.move(to: NSPoint(x: origin + 5, y: 11))
                        pulse.line(to: NSPoint(x: origin + 8, y: 11))
                        pulse.line(to: NSPoint(x: origin + 10, y: 15))
                        pulse.line(to: NSPoint(x: origin + 12, y: 8))
                        pulse.line(to: NSPoint(x: origin + 15, y: 11))
                        pulse.lineWidth = 1.2
                        pulse.stroke()
                    }
                    origin += width(part) + 3
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}


/// Desktop overview is distinct from the compact menu-bar panel.
/// Control Center-inspired overview; does not change the quick panel or
/// network/accounting models. Layout breakpoints concern presentation only.
/// Presentation-only layout policy. The window has a fixed navigation bar;
/// the geometry here measures its remaining content, not the screen.
enum StudioLayout {
    static func overviewNeedsScroll(width: CGFloat, height: CGFloat) -> Bool {
        width < 760 || height < 540
    }
    static func showsInspector(width: CGFloat) -> Bool { width >= 900 }
}

private struct StudioSectionFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct CurrentNetworkBudgetView: View {
    let budget: CurrentNetworkBudget

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(budget.name + " · 本月預算").font(.headline)
            LabeledContent("估計剩餘", value: budget.status)
            if let used = budget.used, let limit = budget.limit, !budget.unavailable {
                ProgressView(value: min(Double(used) / Double(limit), 1))
                Text("已記錄 " + NetworkProfilesModel.usageGB(used) + "／" +
                     NetworkProfilesModel.usageGB(limit)).font(.caption)
                Text(budget.durationEstimate).font(.caption)
                if let projection = budget.monthlyProjection {
                    Text("月底估計 " + CampusDailyUsage.amount(projection.projectedBytes) +
                         " · 近 14 天有紀錄 \(projection.recordedDays) 天")
                    Text(projection.projectedBytes >= limit ? "依近期日用量，月底可能達到月預算" :
                         "依近期日用量，月底估計仍有預算")
                } else {
                    Text("近 14 天至少需有 5 天用量紀錄，才顯示月底估計。")
                }
            }
            Text("本機估計 · 此網路的下載與上傳合計")
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

struct DashboardOverview: View {
    @AppStorage("NetGuard.palette") private var palette = DashboardPalette.classic
    @ObservedObject var model: QuickPanelModel
    let refresh: () -> Void
    let toggleFocus: () -> Void
    let toggleAlerts: () -> Void
    var openNetwork: (() -> Void)? = nil
    var openCampusUsage: (() -> Void)? = nil
    // Only the fixture supplies this callback. Production never measures section
    // frames or publishes an additional geometry stream.
    var onLayout: ((CGSize, [String: CGRect]) -> Void)? = nil
    @State private var showDetails = false

    private var state: QuickPanelState { model.state }
    private var context: DashboardContext { model.context }
    private func amount(_ bytes: Double) -> String {
        for (unit, divisor) in [("GiB", 1_073_741_824.0), ("MiB", 1_048_576.0), ("KiB", 1024.0)] {
            if bytes >= divisor { return String(format: "%.2f %@", bytes / divisor, unit) }
        }
        return String(format: "%.0f B", bytes)
    }
    private var latency: String {
        context.latency.replacingOccurrences(of: "最近量測延遲 ", with: "")
    }
    private var scopeDescription: String {
        if state.download != nil && state.upload != nil { return "本機設定額度估計，非校方確認餘額。" }
        if context.externalDownload != nil && context.externalUpload != nil { return "今日外部網路分類累計；實際配額未確認。" }
        if context.aggregateUsage != nil { return "今日全部網路已觀測合計，含未分類；非目前單一網路用量。" }
        return "配額或分類用量未確認；未確認不代表零流量或不限量。"
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if StudioLayout.overviewNeedsScroll(width: geometry.size.width, height: geometry.size.height) {
                    ScrollView { workspace(wide: false, graphHeight: 150).padding(16) }
                } else {
                    workspace(wide: true, graphHeight: nil)
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .coordinateSpace(name: "studio.overview")
            .onPreferenceChange(StudioSectionFrames.self) { frames in
                onLayout?(geometry.size, frames)
            }
        }
    }

    @ViewBuilder private func measured<V: View>(_ view: V, _ name: String) -> some View {
        if onLayout != nil {
            view.background {
                GeometryReader { geometry in
                    Color.clear.preference(key: StudioSectionFrames.self,
                        value: [name: geometry.frame(in: .named("studio.overview"))])
                }
            }
        } else { view }
    }

    private func workspace(wide: Bool, graphHeight: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            measured(networkHeader, "network")
            measured(metrics(wide: wide), "metrics")
            measured(Text(scopeDescription)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.scope"), "scope")
            if wide {
                HStack(alignment: .top, spacing: 12) {
                    measured(activityCard(graphHeight: graphHeight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading), "activity")
                    VStack(alignment: .leading, spacing: 12) {
                        measured(connectionCard, "connection")
                        measured(controlCard, "controls")
                    }.frame(width: 240)
                }.frame(maxHeight: .infinity, alignment: .top)
            } else {
                activityCard(graphHeight: graphHeight)
                connectionCard
                controlCard
            }
            measured(HStack {
                Label("唯讀本機觀測", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let openCampusUsage { Button("今日網路用量", action: openCampusUsage) }
                Button("觀測與配額說明") { showDetails = true }
                    .buttonStyle(.borderless)
                    .popover(isPresented: $showDetails) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("觀測與配額說明").font(.headline)
                            Text(scopeDescription)
                            if let budget = context.currentBudget {
                                CurrentNetworkBudgetView(budget: budget)
                            }
                            Text(state.forecast)
                            Text(state.provider)
                            Text("自動切換與程序控制尚未開放。")
                            Button("關閉") { showDetails = false }
                        }.font(.subheadline).padding(16).frame(width: 320)
                    }
            }, "footer")
        }
    }

    private var networkHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: context.ssid != nil ? "wifi" : "network")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    let name = context.networkLabel ?? state.networkName
                    Text(name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .help(name)
                    let summary = [context.ssid == context.networkLabel ? nil : context.ssid,
                                   context.networkLabel != nil ? state.networkName : nil,
                                   context.interfaceName].compactMap { $0 }.joined(separator: " · ")
                    if !summary.isEmpty {
                        Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(summary)
                    }
                }
                Spacer(minLength: 4)
                if let openNetwork { Button("網路詳情", action: openNetwork) }
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("重新整理").help("重新整理網路觀測")
            }
            if let budget = context.currentBudget {
                Text(budget.overviewSummary)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(state.diagnostic).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.accessibilityIdentifier("studio.network")
    }

    @ViewBuilder private func metrics(wide: Bool) -> some View {
        if let down = state.download, let up = state.upload {
            metricGrid(wide: wide, downloadLabel: "下載剩餘", uploadLabel: "上傳剩餘",
                       down: down.remaining, up: up.remaining,
                       total: Double(down.used) + Double(up.used), totalLabel: "今日已用合計",
                       downBudget: down, upBudget: up)
        } else if let down = context.externalDownload, let up = context.externalUpload {
            metricGrid(wide: wide, downloadLabel: "今日下載", uploadLabel: "今日上傳",
                       down: down, up: up, total: Double(down) + Double(up), totalLabel: "外部分類合計")
        } else if let usage = context.aggregateUsage {
            metricGrid(wide: wide, downloadLabel: "今日下載合計", uploadLabel: "今日上傳合計",
                       down: usage.received, up: usage.sent, total: Double(usage.received) + Double(usage.sent),
                       totalLabel: "全部網路合計")
        } else {
            metricGrid(wide: wide, downloadLabel: "下載用量", uploadLabel: "上傳用量",
                       down: nil, up: nil, total: nil, totalLabel: "合計")
        }
    }

    private func metricGrid(wide: Bool, downloadLabel: String, uploadLabel: String,
                            down: UInt64?, up: UInt64?, total: Double?, totalLabel: String,
                            downBudget: QuickPanelBudget? = nil, upBudget: QuickPanelBudget? = nil) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10), count: wide ? 4 : 2),
                  alignment: .leading, spacing: 10) {
            metric(downloadLabel, value: down.map { amount(Double($0)) } ?? "未確認", tint: palette.download, budget: downBudget)
            metric(uploadLabel, value: up.map { amount(Double($0)) } ?? "未確認", tint: palette.upload, budget: upBudget)
            metric(totalLabel, value: total.map(amount) ?? "未確認")
            metric("最近延遲", value: latency)
        }.accessibilityIdentifier("studio.metrics")
    }

    private func metric(_ title: String, value: String, tint: Color = .primary,
                        budget: QuickPanelBudget? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 25, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65).foregroundStyle(tint)
                .help(value)
            if let budget {
                ProgressView(value: budget.fraction).tint(tint)
                    .accessibilityLabel(title + "已用比例")
                Text("已用 " + amount(Double(budget.used)) + "／" + amount(Double(budget.limit)))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text(title == "最近延遲" ? "最近有效觀測" : "本機觀測")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .modifier(ControlCenterSurface())
            .accessibilityElement(children: .combine)
    }

    private func activityCard(graphHeight: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("即時網路活動").font(.headline).accessibilityAddTraits(.isHeader)
            if let point = state.throughput.last, state.speedText != "未量測" {
                HStack(spacing: 16) {
                    Label(context.rateUnit.format(point.downloadBytesPerSecond), systemImage: "arrow.down")
                        .foregroundStyle(palette.download).accessibilityLabel("下載速率 " + context.rateUnit.format(point.downloadBytesPerSecond))
                    Label(context.rateUnit.format(point.uploadBytesPerSecond), systemImage: "arrow.up")
                        .foregroundStyle(palette.upload).accessibilityLabel("上傳速率 " + context.rateUnit.format(point.uploadBytesPerSecond))
                }.font(.title3.monospacedDigit())
            } else { Text(state.speedText).font(.subheadline.monospacedDigit()) }
            if state.throughput.count >= 2 {
                ControlCenterTrend(points: state.throughput, rateUnit: context.rateUnit,
                    upload: palette.upload, download: palette.download, graphHeight: graphHeight)
            } else {
                Text("等待連續採樣，尚無可用趨勢").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: graphHeight ?? 70, maxHeight: graphHeight ?? .infinity)
            }
        }.modifier(ControlCenterSurface()).accessibilityIdentifier("studio.activity")
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("連線資訊").font(.headline)
            LabeledContent("介面", value: context.interfaceName ?? "未確認")
            LabeledContent("分類", value: state.networkName)
            Text(context.latency).font(.caption).foregroundStyle(.secondary)
            if let openNetwork { Button("查看網路管理", action: openNetwork).buttonStyle(.borderless) }
        }.font(.subheadline).modifier(ControlCenterSurface())
            .accessibilityIdentifier("studio.connection")
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("快速控制").font(.headline)
            Toggle("重要工作模式", isOn: Binding(get: { state.focusEnabled }, set: { _ in toggleFocus() }))
                .toggleStyle(.switch)
            Text("暫停額外探測，保留流量監控。").font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("本機用量提醒", isOn: Binding(get: { state.alertsEnabled }, set: { _ in toggleAlerts() }))
                .toggleStyle(.switch)
        }.modifier(ControlCenterSurface()).accessibilityIdentifier("studio.controls")
    }
}

private struct ControlCenterSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

/// Both directions use the same peak and the same sample timestamps. Missing
/// intervals are not filled; a measured zero is drawn as a small baseline mark.
private struct ControlCenterTrend: View {
    let points: [ThroughputPoint]
    let rateUnit: RateDisplayUnit
    let upload: Color
    let download: Color
    var graphHeight: CGFloat? = 132

    var body: some View {
        let peak = points.map { max($0.uploadBytesPerSecond, $0.downloadBytesPerSecond) }.max() ?? 0
        let span = max(0, (points.last?.uptime ?? 0) - (points.first?.uptime ?? 0))
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("↑ 上傳").foregroundStyle(upload)
                Text("↓ 下載").foregroundStyle(download)
                Spacer()
                Text("峰值 " + rateUnit.format(peak)).foregroundStyle(.secondary)
            }.font(.caption)
            Canvas { context, size in
                let mid = size.height / 2
                let half = max(0, mid - 4)
                let scale = max(1, peak)
                let start = points.first?.uptime ?? 0
                let width = max(1, min(8, size.width / CGFloat(max(points.count, 1)) * 0.65))
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: mid))
                baseline.addLine(to: CGPoint(x: size.width, y: mid))
                context.stroke(baseline, with: .color(.secondary.opacity(0.35)), lineWidth: 1)
                guard span > 0 else { return }
                for point in points {
                    let x = CGFloat((point.uptime - start) / span) * max(0, size.width - width)
                    let uh = max(0.8, CGFloat(point.uploadBytesPerSecond / scale) * half)
                    let dh = max(0.8, CGFloat(point.downloadBytesPerSecond / scale) * half)
                    context.fill(Path(CGRect(x: x, y: mid - uh - 1, width: width, height: uh)), with: .color(upload))
                    context.fill(Path(CGRect(x: x, y: mid + 1, width: width, height: dh)), with: .color(download))
                }
            }
            .frame(minHeight: graphHeight ?? 70, maxHeight: graphHeight ?? .infinity)
            .accessibilityHidden(true)
            HStack {
                Text(String(format: "%.0f 秒前", span))
                Spacer()
                Text("最近有效採樣")
            }.font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
