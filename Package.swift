// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NCHUNetGuard",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "NetGuardCore",
            targets: ["NetGuardCore"]
        )
    ],
    targets: [
        .target(
            name: "NetGuardCore",
            path: "Sources/NetGuardCore"
        ),
        .testTarget(
            name: "NetGuardCoreTests",
            dependencies: ["NetGuardCore"],
            path: "tests/NetGuardCoreTests"
        )
    ]
)
