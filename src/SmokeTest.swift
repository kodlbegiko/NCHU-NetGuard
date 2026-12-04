#if SWIFT_PACKAGE
import NetGuardCore
#endif
import Cocoa
import SwiftUI
import Foundation

/// Explicit fixture-only launch path. Never constructs the production
/// delegate, reads its preferences/history, starts probes, or invokes actions.
final class NetGuardSmokeDelegate: NSObject, NSApplicationDelegate {
    private var windows: [NSWindow] = []
    private var status: NSStatusItem?
    private var timing: [String: [String: Double]] = [:]

    private func fail(_ stage: String) -> Never {
        FileHandle.standardError.write(Data(("NETGUARD_SMOKE_FAIL " + stage + "\n").utf8))
        exit(1)
    }

    private func host<V: View>(_ root: V, title: String, width: CGFloat, height: CGFloat) {
        let started = ProcessInfo.processInfo.systemUptime
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        // Explicit window and hosting-view geometry before asynchronous layout.
        // NSHostingController may initially report a zero-sized SwiftUI view.
        window.setContentSize(NSSize(width: width, height: height))
        controller.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.orderFront(nil)
        windows.append(window)
        timing[title] = ["construction_ms": (ProcessInfo.processInfo.systemUptime - started) * 1000]
    }

    /// Interactive fixture for checking the first-run flow in a real window.
    /// The model and ledger stay in memory.
    private func hostOnboarding() {
        let profiles = NetworkProfilesModel()
        let profileID = String(repeating: "a", count: 64)
        let ssid = "Fixture Wi-Fi"
        let day = "2026-12-03"
        profiles.setEnabled = { [weak profiles] enabled in
            profiles?.enabled = enabled
            profiles?.ssid = enabled ? ssid : nil
            profiles?.canRemember = enabled
            profiles?.contextID = UUID()
        }
        profiles.save = { [weak profiles] token, name, scope, remember, _ in
            guard let profiles, token == profiles.contextID, remember,
                  let profile = SavedNetworkProfile(id: profileID, ssid: ssid, alias: name, category: scope)
            else { return false }
            profiles.saved = [profile]
            profiles.matchedProfileID = profileID
            profiles.contextID = UUID()
            return true
        }
        host(NetworkOnboardingView(profiles: profiles, saveCurrentBudget: { token, id, limit in
            guard token == profiles.contextID, id == profileID, let prior = profiles.saved.first,
                  let updated = SavedNetworkProfile(id: id, ssid: prior.ssid, alias: prior.alias,
                                                    category: prior.category, monthlyBudgetGB: limit)
            else { return false }
            profiles.saved = [updated]
            // Give the UI a run-loop turn to render the awaiting-use state first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                let unusedDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                if var ledger = try? ProfileTrafficLedger(directory: unusedDirectory, month: "2026-12") {
                    try? ledger.add(profileID: id, day: day, received: 200_000_000, sent: 50_000_000)
                    profiles.usage[id] = ledger.reading(profileID: id)
                }
            }
            return true
        }, finish: { NSApp.terminate(nil) }), title: "NetGuard · 首次使用引導", width: 480, height: 430)
        windows.last?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Bundle.main.url(forResource: "popover", withExtension: "html") != nil,
              Bundle.main.url(forResource: "traffic_monitor", withExtension: "py") != nil
        else { fail("bundle resources") }

        if CommandLine.arguments.dropFirst().contains("--netguard-onboarding-fixture") {
            hostOnboarding()
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { fail("status item") }
        button.title = "NetGuard Smoke"
        status = item

        // Fixture-only menu-bar rendering. No production delegate or counters.
        var chartWindow = ThroughputWindow()
        chartWindow.ingest(identity: "fixture", uptime: 1, download: 128, upload: 32)
        chartWindow.ingest(identity: "fixture", uptime: 2, download: 0, upload: 0)
        let measuredDashboard = MenuBarDashboard(upload: "↑ 剩 3.58 GiB", download: "↓ 剩 5.82 GiB",
            description: "Fixture", points: chartWindow.recent(at: 2), warning: false)
        let unknownDashboard = MenuBarDashboard(upload: "↑ —", download: "↓ —",
            description: "Fixture unknown", points: [], warning: false)
        let changedUsage = MenuBarDashboard(upload: "↑ 剩 3.57 GiB", download: "↓ 剩 5.82 GiB",
            description: "Fixture", points: chartWindow.recent(at: 2), warning: false)
        let warningDashboard = MenuBarDashboard(upload: measuredDashboard.upload, download: measuredDashboard.download,
            description: "Fixture", points: chartWindow.recent(at: 2), warning: true)
        guard !changedUsage.shouldRender(after: measuredDashboard, elapsed: 1, periodic: true, busy: false),
              changedUsage.shouldRender(after: measuredDashboard, elapsed: 12, periodic: true, busy: false),
              changedUsage.shouldRender(after: measuredDashboard, elapsed: 1, periodic: true, busy: true),
              changedUsage.shouldRender(after: measuredDashboard, elapsed: 1, periodic: false, busy: false),
              warningDashboard.shouldRender(after: measuredDashboard, elapsed: 1, periodic: true, busy: false),
              unknownDashboard.shouldRender(after: measuredDashboard, elapsed: 1, periodic: true, busy: false)
        else { fail("menu bar idle redraw policy") }
        guard BarComponent.decode("speed,graph,speed,bad") == [.speed, .graph],
              BarComponent.decode("") == [.graph, .capacity],
              BarComponent.decode("invalid") == [.graph, .capacity] else { fail("bar preferences") }
        let customDashboard = MenuBarDashboard(upload: "↑ Left 3.58 GiB", download: "↓ Left 5.82 GiB",
            description: "Local estimate", points: [], warning: false, components: [.icon, .speed, .status, .network],
            speedUpload: "↑ —", speedDownload: "↓ —", statusText: "?", english: true, palette: .ocean, networkName: "Fixture Wi-Fi")
        guard !customDashboard.accessibilityDescription.contains("Left"),
              customDashboard.accessibilityDescription.contains("Fixture Wi-Fi"),
              customDashboard.accessibilityDescription.contains("↑ —") else { fail("bar component labels") }
        let zeroBins = measuredDashboard.bins
        guard zeroBins.count == 16, zeroBins.contains(where: { $0.download == nil }),
              zeroBins.contains(where: { $0.download == 128 && $0.upload == 32 }),
              unknownDashboard.bins.allSatisfy({ $0.upload == nil && $0.download == nil }) else {
            fail("menu-bar observation bins")
        }
        for name: NSAppearance.Name in [.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { fail("menu-bar appearance") }
            for dashboard in [measuredDashboard, unknownDashboard, customDashboard] {
                let image = dashboard.image(appearance: appearance)
                guard image.size.height == 22, image.size.width >= 18,
                      image.tiffRepresentation != nil else { fail("menu-bar rendering") }
            }
        }
        button.image = measuredDashboard.image(appearance: button.effectiveAppearance)

        let monthBudget = CurrentNetworkBudget(name: "Fixture hotspot", limit: 1_000_000_000,
                                               used: 250_000_000, unavailable: false)
        guard monthBudget.remaining == 750_000_000,
              CurrentNetworkBudget(name: "Fixture", limit: 1_000_000_000, used: nil, unavailable: false).remaining == nil,
              CurrentNetworkBudget(name: "Fixture", limit: nil, used: 10, unavailable: false).status == "未設定月預算",
              CurrentNetworkBudget(name: "Fixture", limit: 10, used: 20, unavailable: false).remaining == 0,
              CurrentNetworkBudget(name: "Fixture", limit: 10, used: 1, unavailable: true).remaining == nil
        else { fail("current network budget states") }

        let usageFixture = CampusDailyUsage(dorm: DailyScopeTotals(), unclassified: DailyScopeTotals(received: 100))
        let usageText = usageFixture.notificationBody
        let localEvening = ISO8601DateFormatter().date(from: "2026-12-03T13:00:00Z")
        guard usageFixture.hasCampusSamples,
              usageText.contains("宿舍網路　下載 0 B · 上傳 0 B"),
              usageText.contains("校園 Wi-Fi　未量測"),
              usageText.contains("未分類　"),
              CampusDailyUsage.quotaReading(used: nil, limit: 7_000_000_000) == "已用與估計剩餘尚未量測",
              CampusDailyUsage.quotaReading(used: 8_000_000_000, limit: 7_000_000_000).hasSuffix("估計剩 0 B"),
              let localEvening,
              CampusDailyUsage.shouldSendDaily(day: "2026-12-03", lastSent: nil, now: localEvening),
              !CampusDailyUsage.shouldSendDaily(day: "2026-12-03", lastSent: nil,
                                               now: localEvening.addingTimeInterval(-1)),
              !CampusDailyUsage.shouldSendDaily(day: "2026-12-03", lastSent: "2026-12-03", now: localEvening)
        else { fail("campus usage notification evidence") }

        let fixtureProfiles = NetworkProfilesModel()
        fixtureProfiles.ssid = "Fixture Wi-Fi"
        fixtureProfiles.canEdit = true
        fixtureProfiles.canRemember = true
        var saves = 0
        var appliedScope = false
        fixtureProfiles.save = { _, _, _, _, applyScope in
            saves += 1
            appliedScope = applyScope
            return true
        }
        var draft = NetworkProfileDraft(model: fixtureProfiles)
        guard draft.commit(to: fixtureProfiles) == nil, saves == 0 else { fail("unchanged profile draft") }
        draft.name = "Fixture alias"
        guard draft.commit(to: fixtureProfiles) == nil, saves == 1, !appliedScope else { fail("name only profile edit") }
        draft.category = .external
        guard draft.commit(to: fixtureProfiles) == nil, saves == 2, appliedScope else { fail("explicit classification") }
        fixtureProfiles.contextID = UUID()
        guard draft.commit(to: fixtureProfiles) != nil, saves == 2 else { fail("stale profile draft") }
        draft = NetworkProfileDraft(model: fixtureProfiles)
        draft.remember = true
        guard draft.commit(to: fixtureProfiles) != nil, saves == 2 else { fail("empty remembered name") }
        draft.name = "Fixture alias"
        fixtureProfiles.save = { _, _, _, _, _ in false }
        guard draft.commit(to: fixtureProfiles) != nil else { fail("profile save failure") }
        fixtureProfiles.save = { _, _, _, _, _ in false }
        let quick = QuickPanelModel()
        quick.state = QuickPanelState(networkName: "Fixture campus", connectionKnown: true, scope: .dorm,
            received: 1024, sent: 512, receiveLimit: 7 * 1_073_741_824, sendLimit: 4 * 1_073_741_824,
            speedText: "↓ 0 B/s   ↑ 0 B/s", diagnostic: "Fixture", forecast: "Fixture", provider: "未確認",
            focusEnabled: false, alertsEnabled: false, throughput: chartWindow.recent(at: 2))
        quick.context = DashboardContext(interfaceName: "en0", campusUsage: usageFixture, canClassifyCurrentNetwork: true, currentBudget: monthBudget)
        host(QuickPanel(model: quick, refresh: {}, toggleFocus: {}, toggleAlerts: {},
            openHistory: {}, openSettings: {}, openManagement: {}, openAdvanced: {}, profiles: fixtureProfiles, campusNotice: CampusUsageNoticeModel()),
            title: "Smoke · Quick panel", width: 380, height: 570)

        let settings = NetGuardSettingsModel()
        host(NetGuardSettingsView(model: settings, setAlerts: { _ in }, setFocus: { _ in },
            setNativePreview: { _ in }, setDisplayMode: { _ in }, setRateUnit: { _ in },
            saveBudget: { _, _ in }, clearBudget: {}, createBackup: {}, inspectBackup: {},
            createBundle: {}, inspectBundle: {}, recoverBundle: {}),
            title: "Smoke · Settings", width: 500, height: 540)

        let management = ManagementModel()
        management.snapshot = ManagementSnapshot(scopes: ["en0": .external],
            defaultInterface: "en0", connectionKnown: true, latencyStatus: "Fixture",
            processRows: [], processAge: nil, focusEnabled: false,
            diagnosticInput: DiagnosticInput(connected: true, scope: .external,
                persistenceHealthy: true, sampleGapCount: 0, providerFresh: false),
            providerStatus: "Fixture")
        management.automation = AutomationSnapshot(alertsEnabled: false, focusEnabled: false,
            sleeping: false, assessment: nil, ledger: QuotaAlertLedger(),
            day: "2026-11-25", ledgerStatus: "Fixture")
        let fixtureManagement = ManagementView(model: management, refresh: {}, openProvider: {},
            setAlerts: { _ in }, setFocus: { _ in }, saveObservationRules: { _ in }, setHistoryEnabled: { _ in }, setAgentHistoryEnabled: { _ in }, reloadAgentHistory: {}, deleteAgentHistory: {},
            setProcessBackground: { _ in }, reloadHistory: {}, diagnoseConnection: {}, testDNS: {}, measureFlow: { _ in },
            configureTrafficEvents: { _ in }, setEventNotifications: { _ in }, saveEventArchive: {}, loadEventArchive: {},
            clearEventArchive: {}, clearTrafficEvents: {}, startConnectionSession: { _, _ in },
            stopConnectionSession: {}, saveConnectionArchive: {}, loadConnectionArchive: {},
            deleteConnectionArchive: { _ in }, setHistoryRetention: { _ in }, deleteHistory: {}, centerPage: .network, profiles: fixtureProfiles)
        let center = CenterNavigation()
        center.page = .overview
        guard !StudioLayout.overviewNeedsScroll(width: 1000, height: 600),
              !StudioLayout.overviewNeedsScroll(width: 760, height: 540),
              StudioLayout.overviewNeedsScroll(width: 520, height: 600),
              StudioLayout.overviewNeedsScroll(width: 1000, height: 360),
              !StudioLayout.showsInspector(width: 760),
              StudioLayout.showsInspector(width: 1200) else { fail("studio layout policy") }
        let grouped = CenterSection.allCases.flatMap(\.pages)
        guard CenterSection.allCases.count == 5, grouped.count == 8,
              Set(grouped) == Set(CenterPage.allCases),
              grouped.allSatisfy({ CenterSection.containing($0).pages.contains($0) }),
              CenterSection.containing(.automation) == .settings,
              CenterSection.containing(.ai) == .programs,
              CenterSection.containing(.diagnostics) == .network else { fail("control center routes") }
        guard CenterPage.allCases.count == 8, !CenterPage.overview.usesManagement,
              !CenterPage.history.usesManagement, !CenterPage.settings.usesManagement,
              CenterPage.ai.usesManagement, CenterPage.network.usesManagement else { fail("center routing") }
        var overviewGeometry: (CGSize, [String: CGRect])?
        host(ManagementCenter(navigation: center, select: { center.page = $0 },
            content: { page in
                if page == .overview {
                    return AnyView(DashboardOverview(model: quick, refresh: {}, toggleFocus: {}, toggleAlerts: {},
                        openNetwork: { center.page = .network },
                        onLayout: { size, frames in overviewGeometry = (size, frames) }))
                }
                return AnyView(fixtureManagement)
            }),
            title: "Smoke · Management", width: 1000, height: 650)

        guard let row = try? HistoryDay(day: "2026-11-24", total: 15, download: 10, upload: 5) else {
            fail("history fixture")
        }
        host(HistoryAnalyticsView(records: [row], scopedRecords: [:], today: "2026-11-25", storageHealthy: true),
            title: "Smoke · History", width: 560, height: 560)

        // First lay out the desktop overview with bounded measured fixture data.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.windows.indices.contains(2),
                  let overview = self.windows[2].contentView else {
                self?.fail("center overview fixture")
                exit(1)
            }
            overview.layoutSubtreeIfNeeded()
            guard overview.bounds.width > 0, overview.bounds.height > 0 else {
                self.fail("center overview layout")
            }
            let required = ["network", "metrics", "scope", "activity", "connection", "controls", "footer"]
            guard let (size, frames) = overviewGeometry,
                  !StudioLayout.overviewNeedsScroll(width: size.width, height: size.height),
                  required.allSatisfy({ key in
                      guard let frame = frames[key] else { return false }
                      return frame.width > 0 && frame.height > 0 &&
                          frame.minX >= -1 && frame.minY >= -1 &&
                          frame.maxX <= size.width + 1 && frame.maxY <= size.height + 1
                  }) else { self.fail("studio overview first viewport") }
            self.timing["Smoke · Management"]?["first_viewport_sections"] = Double(required.count)
            // Render the external observation state in the compact panel and
            // navigate the same center window to the network page.
            quick.state = QuickPanelState(networkName: "Fixture external", connectionKnown: true,
                scope: .external, received: 0, sent: 0, receiveLimit: 0, sendLimit: 0,
                speedText: "未量測", diagnostic: "Fixture", forecast: "未確認", provider: "未確認",
                focusEnabled: false, alertsEnabled: false)
            quick.context = DashboardContext(externalDownload: 1024, externalUpload: 512, interfaceName: "en0")
            self.windows[2].setContentSize(NSSize(width: 540, height: 390))
            // Lay out the compact overview before navigating to the network page.
            self.windows[2].contentView?.layoutSubtreeIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            center.page = .network
        }

        // Give AppKit and SwiftUI a run-loop turn to lay out hosted content.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.windows.count == 4, self.status?.button != nil else {
                self?.fail("window lifetime")
                exit(1)
            }
            for window in self.windows {
                guard let view = window.contentView, let controller = window.contentViewController else {
                    self.fail("missing window content: " + window.title)
                }
                let started = ProcessInfo.processInfo.systemUptime
                view.layoutSubtreeIfNeeded()
                controller.view.layoutSubtreeIfNeeded()
                self.timing[window.title]?["layout_ms"] = (ProcessInfo.processInfo.systemUptime - started) * 1000
                guard view.bounds.width > 0, view.bounds.height > 0,
                      controller.view.bounds.width > 0, controller.view.bounds.height > 0 else {
                    self.fail("window layout: " + window.title)
                }
                window.orderOut(nil)
            }
            if let item = self.status { NSStatusBar.system.removeStatusItem(item) }
            self.status = nil
            self.windows.removeAll()
            guard let bytes = try? JSONSerialization.data(withJSONObject: self.timing, options: [.sortedKeys]),
                  let json = String(data: bytes, encoding: .utf8) else { self.fail("timing evidence") }
            FileHandle.standardOutput.write(Data(("NETGUARD_FIXTURE_TIMING " + json + "\n").utf8))
            FileHandle.standardOutput.write(Data("NETGUARD_SMOKE_OK fixture-native-views=4 status-item=1 resources=2\n".utf8))
            NSApplication.shared.terminate(nil)
        }
    }
}
