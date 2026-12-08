import SwiftUI

@main
struct NetGuardApp: App {
    @State private var viewModel = NetGuardViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(viewModel: viewModel)
        } label: {
            Label(viewModel.menuBarTitle, systemImage: "network.badge.shield.half.filled")
        }
        .menuBarExtraStyle(.window)

        Window("NCHU-NetGuard", id: "dashboard") {
            MainDashboardView(viewModel: viewModel)
        }
        .defaultSize(width: 780, height: 520)
    }
}
