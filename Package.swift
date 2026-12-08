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
        ),
        .library(
            name: "TrafficEngine",
            targets: ["TrafficEngine"]
        )
    ],
    targets: [
        .target(
            name: "NetGuardCore",
            path: "Sources/NetGuardCore"
        ),
        .target(
            name: "TrafficEngine",
            dependencies: ["NetGuardCore"],
            path: "Sources/TrafficEngine"
        ),
        .testTarget(
            name: "NetGuardCoreTests",
            dependencies: ["NetGuardCore"],
            path: "tests/NetGuardCoreTests"
        ),
        .testTarget(
            name: "TrafficEngineTests",
            dependencies: ["TrafficEngine", "NetGuardCore"],
            path: "tests/TrafficEngineTests"
        )
    ]
)
