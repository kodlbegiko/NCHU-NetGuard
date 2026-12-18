import AppKit
import DataStore
import Darwin
import NetGuardCore
import SwiftUI
import TrafficEngine
@preconcurrency import UserNotifications

/// Native AppKit entry point that drives `NSStatusItem` directly without SwiftUI `MenuBarExtra`
/// hosting/AutoLayout overhead, and instantiates Popover & Dashboard SwiftUI hierarchies lazily
/// on demand (releasing them when closed to minimize steady-state CPU and physical memory).
@main
@MainActor
enum NetGuardAppMain {
    static func main() {
        if CommandLine.arguments.dropFirst().contains("--build-info") {
            guard CommandLine.arguments.count == 2 else { exit(EXIT_FAILURE) }
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(NativeBuildIdentity.current)
                print(String(decoding: data, as: UTF8.self))
                return
            } catch {
                exit(EXIT_FAILURE)
            }
        }
        if CommandLine.arguments.dropFirst().contains("--fixture-smoke") {
            guard CommandLine.arguments.count == 2, NativeFixtureSmoke.run() else {
                print("NETGUARD_PACKAGED_FIXTURES_FAILED")
                exit(EXIT_FAILURE)
            }
            print(NativeFixtureSmoke.successLine)
            return
        }
        if CommandLine.arguments.dropFirst().contains("--fixture-instance-lease") {
            guard CommandLine.arguments.count == 2 else { exit(EXIT_FAILURE) }
            exit(NativeInstanceFixture.run())
        }

        let lease: LocalInstanceLease
        do {
            let path = LocalInstanceLease.fileURL(in: FileManager.default.homeDirectoryForCurrentUser)
            lease = try LocalInstanceLease(fileURL: path)
        } catch LocalInstanceLeaseError.alreadyRunning {
            reportLaunchProblem(alreadyRunning: true)
            return
        } catch {
            reportLaunchProblem(alreadyRunning: false)
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = NetGuardAppDelegate()
        app.delegate = delegate
        withExtendedLifetime((delegate, lease)) {
            app.run()
        }
    }

    private static func reportLaunchProblem(alreadyRunning: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate()
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let alert = NSAlert()
        alert.alertStyle = .warning
        if alreadyRunning {
            alert.messageText = chinese ? "NetGuard 已在執行" : "NetGuard is already running"
            alert.informativeText = chinese
                ? "請使用現有的選單列圖示，或正常退出原本版本，再開啟這一份。"
                : "Use the existing menu bar item, or quit that copy before opening this one."
        } else {
            alert.messageText = chinese ? "NetGuard 無法開始記錄" : "NetGuard could not start recording"
            alert.informativeText = chinese
                ? "無法取得本機帳本的使用權。帳本沒有被更動。"
                : "Could not get exclusive access to local history. The ledger was not changed."
        }
        alert.addButton(withTitle: chinese ? "好" : "OK")
        alert.runModal()
    }
}

@MainActor
final class NetGuardAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private var viewModel: NetGuardViewModel?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var dashboardWindow: NSWindow?
    private var lastAppliedLength: CGFloat = -1
    private var terminationGate = LedgerTerminationGate()

    private lazy var compactSymbolImage: NSImage? = {
        let img = NSImage(systemSymbolName: "network.badge.shield.half.filled", accessibilityDescription: "NCHU-NetGuard")
        img?.isTemplate = true
        return img
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        let vm = NetGuardViewModel()
        self.viewModel = vm

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item
        MenuBarSparklineRenderer.appearanceProvider = { [weak item] in
            item?.button?.effectiveAppearance
        }
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "NCHU-NetGuard"
        }

        vm.onMenuBarVisualUpdate = { [weak self] style, title, image in
            self?.applyMenuBarVisual(style: style, title: title, image: image)
        }
        vm.emitCurrentMenuBarVisual()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix("quota.v1.") ? [.banner, .list] : []
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let viewModel else { return .terminateNow }
        guard let ticket = terminationGate.begin() else { return .terminateLater }
        let save = Task { [weak self] in
            let saved = await viewModel.finishLedgerBeforeTermination()
            self?.finishTermination(ticket, saved: saved, application: sender)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.finishTermination(ticket, saved: false, application: sender) else { return }
            save.cancel()
        }
        return .terminateLater
    }

    @discardableResult
    private func finishTermination(_ ticket: UUID, saved: Bool, application: NSApplication) -> Bool {
        guard terminationGate.finish(ticket) else { return false }
        UserDefaults.standard.set(!saved, forKey: "netguard_previous_exit_unconfirmed")
        application.reply(toApplicationShouldTerminate: true)
        return true
    }

    private func applyMenuBarVisual(style: MenuBarDisplayStyle, title: String, image: NSImage?) {
        guard let item = statusItem, let button = item.button else { return }
        switch style {
        case .compactQuota:
            if lastAppliedLength != NSStatusItem.variableLength {
                item.length = NSStatusItem.variableLength
                lastAppliedLength = NSStatusItem.variableLength
            }
            button.image = compactSymbolImage
            button.imagePosition = .imageLeading
            button.title = " " + title
        case .sparklineSpeed, .sparklineSpeedAndQuota:
            if let img = image {
                let targetWidth = img.size.width + 6.0
                if lastAppliedLength != targetWidth {
                    item.length = targetWidth
                    lastAppliedLength = targetWidth
                }
                if !button.title.isEmpty { button.title = "" }
                if button.imagePosition != .imageOnly { button.imagePosition = .imageOnly }
                button.image = img
            } else {
                button.image = compactSymbolImage
                button.imagePosition = .imageLeading
                button.title = " " + title
            }
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button, let vm = viewModel else { return }
        if let pop = popover, pop.isShown {
            pop.performClose(sender)
            return
        }
        let pop = popover ?? {
            let p = NSPopover()
            p.behavior = .transient
            p.animates = true
            p.delegate = self
            self.popover = p
            return p
        }()
        let contentView = MenuBarContentView(viewModel: vm) { [weak self] tab in
            self?.openDashboard(tab: tab)
        }
        let host = NSHostingController(rootView: contentView)
        host.sizingOptions = .preferredContentSize
        let fitted = host.sizeThatFits(in: NSSize(width: 368, height: 860))
        pop.contentSize = NSSize(width: 368, height: max(520, fitted.height))
        pop.contentViewController = host
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func popoverDidClose(_ notification: Notification) {
        // Release SwiftUI Popover + Charts backing memory when closed
        popover?.contentViewController = nil
    }

    private func openDashboard(tab: String) {
        guard let vm = viewModel else { return }
        vm.requestedDashboardTab = tab
        popover?.performClose(nil)

        if let win = dashboardWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let host = NSHostingController(rootView: MainDashboardView(viewModel: vm))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "NCHU-NetGuard"
        win.toolbarStyle = .unified
        win.minSize = NSSize(width: 900, height: 620)
        win.contentViewController = host
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.dashboardWindow = win
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === dashboardWindow else { return }
        // Release full 6-tab Dashboard SwiftUI hierarchy when window closes
        win.contentViewController = nil
        dashboardWindow = nil
    }
}
