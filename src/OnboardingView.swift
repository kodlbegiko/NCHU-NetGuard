#if SWIFT_PACKAGE
import NetGuardCore
#endif
import SwiftUI

struct NetworkOnboardingView: View {
    @ObservedObject var profiles: NetworkProfilesModel
    let saveCurrentBudget: (UUID, String, UInt64) -> Bool
    let finish: () -> Void

    var body: some View {
        NetworkOnboardingSteps(profiles: profiles, contextID: profiles.contextID,
                               saveCurrentBudget: saveCurrentBudget, finish: finish)
            .id(profiles.contextID)
    }
}

private struct NetworkOnboardingSteps: View {
    @ObservedObject var profiles: NetworkProfilesModel
    let contextID: UUID
    let saveCurrentBudget: (UUID, String, UInt64) -> Bool
    let finish: () -> Void
    @State private var name = ""
    @State private var budgetText = ""
    @State private var error: String?

    private var profile: SavedNetworkProfile? {
        profiles.saved.first { $0.id == profiles.matchedProfileID }
    }

    private var step: Int {
        guard let profile else { return 1 }
        return profile.monthlyBudgetGB == nil ? 2 : 3
    }

    private var enteredBudget: UInt64? {
        SavedNetworkProfile.parseMonthlyBudget(budgetText)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("NetGuard", systemImage: "wifi")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                ProgressView(value: Double(step), total: 3)
                    .accessibilityLabel("設定進度")
                    .accessibilityValue("第 \(step) 步，共 3 步")
                if let profile {
                    if let budget = profile.monthlyBudgetGB {
                        summary(profile, budget: budget)
                    } else {
                        budgetForm(profile)
                    }
                } else if profiles.onboardingConnection == true {
                    networkForm
                } else {
                    connectionStatus
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button(step == 3 ? "完成" : "稍後設定", action: finish)
                    .keyboardShortcut(step == 3 ? .defaultAction : .cancelAction)
                Spacer()
                if step < 3 {
                    Text("可按右鍵點選選單列的 NetGuard，再開啟首次使用引導。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            .background(.bar)
        }
    }

    private var connectionStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("辨識目前網路").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if profiles.onboardingConnection == nil {
                ProgressView("正在等待目前網路的有效樣本")
                    .controlSize(.small)
            } else {
                Text("尚未辨識到可用連線。請連上 Wi-Fi 或有線網路，NetGuard 會重新辨識。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var networkForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(profiles.isEthernet ? "儲存目前的有線網路" : "儲存目前的 Wi-Fi")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if profiles.isEthernet {
                if profiles.canRemember {
                    TextField("自訂名稱（選填）", text: $name, prompt: Text("有線網路"))
                        .textFieldStyle(.roundedBorder)
                    Button("儲存有線網路") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let alias = trimmed.isEmpty ? SavedNetworkProfile.ethernetLabel : trimmed
                        error = profiles.save(contextID, alias, profiles.scope, true, false)
                            ? nil : "有線網路未能儲存。請確認連線仍相同，再試一次。"
                    }.buttonStyle(.borderedProminent)
                } else {
                    Text(profiles.message).foregroundStyle(.secondary)
                }
            } else if !profiles.enabled || profiles.ssid == nil {
                Text("NetGuard 會在這台 Mac 記錄流量。辨識 Wi-Fi 名稱需要 macOS 的定位服務授權。")
                    .foregroundStyle(.secondary)
                if profiles.wifiPermissionBlocked {
                    Text("請到「系統設定 → 隱私權與安全性 → 定位服務」允許 NetGuard。")
                        .foregroundStyle(.secondary)
                } else if profiles.enabled {
                    Text("尚未讀到 Wi-Fi 名稱。請確認 Mac 已連上 Wi-Fi，並查看系統授權提示。")
                        .foregroundStyle(.secondary)
                }
                Button(profiles.enabled ? "重新讀取 Wi-Fi" : "辨識目前的 Wi-Fi") {
                    if profiles.enabled { profiles.requestPermission() } else { profiles.setEnabled(true) }
                }.buttonStyle(.borderedProminent)
            } else if let ssid = profiles.ssid {
                LabeledContent("目前 Wi-Fi", value: ssid)
                if !profiles.canRemember {
                    Text(profiles.message).foregroundStyle(.secondary)
                } else if !profiles.linkableProfiles.isEmpty {
                    Text("這個 Wi-Fi 名稱已有設定檔。確認是同一個網路後，可以沿用原帳本。")
                        .foregroundStyle(.secondary)
                    ForEach(profiles.linkableProfiles) { existing in
                        Button("接回「\(existing.alias)」帳本") {
                            error = profiles.linkAssociation(contextID, existing.id)
                                ? nil : "無法接回帳本，請確認目前連線後再試。"
                        }
                    }
                } else {
                    TextField("自訂名稱（選填）", text: $name, prompt: Text(ssid))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("自訂名稱（選填）")
                    Button("儲存 Wi-Fi") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        error = profiles.save(contextID, trimmed.isEmpty ? ssid : trimmed, profiles.scope, true, false)
                            ? nil : "Wi-Fi 未能儲存。請確認名稱有效、連線仍相同，再試一次。"
                    }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func budgetForm(_ profile: SavedNetworkProfile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("設定每月流量預算").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            LabeledContent("網路", value: profile.alias)
            Text("填入預計給這個網路使用的額度。下載與上傳合計，每月 1 日以台北時間重新起算。")
                .foregroundStyle(.secondary)
            HStack {
                TextField("每月流量預算（GB）", text: $budgetText, prompt: Text("1–10,000"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("每月流量預算（GB）")
                Text("GB").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Button("儲存預算") {
                guard let enteredBudget else { return }
                error = saveCurrentBudget(contextID, profile.id, enteredBudget)
                    ? nil : "預算未能儲存。請確認目前連線後再試一次。"
            }.buttonStyle(.borderedProminent).disabled(enteredBudget == nil)
        }
    }

    private func summary(_ profile: SavedNetworkProfile, budget: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("查看本月估計剩餘").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            readingRow("網路", value: profile.alias)
            readingRow("每月預算", value: "\(budget) GB")
            if profiles.ledgerUnavailable {
                Text("帳本目前無法更新，估計剩餘暫時無法顯示。").foregroundStyle(.secondary)
            } else if let usage = profiles.usage[profile.id], let remaining = usage.remaining(monthlyGB: budget) {
                readingRow("本月已記錄", value: NetworkProfilesModel.usageGB(usage.total))
                readingRow("估計剩餘", value: NetworkProfilesModel.usageGB(remaining)).font(.headline)
            } else {
                readingRow("估計剩餘", value: "等待此網路的用量紀錄")
            }
            Text("估計剩餘是你設定的預算扣除這台 Mac 在此網路記錄的下載與上傳。手機或學校顯示的官方用量可能不同。")
                .foregroundStyle(.secondary)
            Text("之後可在 Studio → 網路 → 我的網路查看。").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func readingRow(_ label: String, value: String) -> some View {
        LabeledContent(label, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}
