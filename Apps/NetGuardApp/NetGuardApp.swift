import AppKit
import SwiftUI

final class NetGuardAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep cold launch lightweight as a pure menu bar agent without auto-restoring the Dashboard window.
        DispatchQueue.main.async {
            for window in NSApp.windows where window.title == "NCHU-NetGuard" {
                window.close()
            }
        }
    }
}

@main
struct NetGuardApp: App {
    @NSApplicationDelegateAdaptor(NetGuardAppDelegate.self) private var appDelegate
    @State private var viewModel = NetGuardViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(viewModel: viewModel)
        } label: {
            if viewModel.menuBarStyle == .compactQuota {
                Label(viewModel.menuBarTitle, systemImage: "network.badge.shield.half.filled")
            } else if let img = viewModel.menuBarImage {
                Image(nsImage: img)
                    .accessibilityLabel("NetGuard \(viewModel.menuBarTitle)")
            } else {
                Label(viewModel.menuBarTitle, systemImage: "network.badge.shield.half.filled")
            }
        }
        .menuBarExtraStyle(.window)

        Window("NCHU-NetGuard", id: "dashboard") {
            MainDashboardView(viewModel: viewModel)
        }
        .defaultSize(width: 860, height: 600)
    }
}
