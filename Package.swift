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
        ),
        .library(
            name: "RecoveryEngine",
            targets: ["RecoveryEngine"]
        ),
        .library(
            name: "NetworkEngine",
            targets: ["NetworkEngine"]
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
        .target(
            name: "RecoveryEngine",
            dependencies: ["NetGuardCore"],
            path: "Sources/RecoveryEngine"
        ),
        .target(
            name: "NetworkEngine",
            dependencies: ["NetGuardCore", "RecoveryEngine"],
            path: "Sources/NetworkEngine"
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
        ),
        .testTarget(
            name: "RecoveryEngineTests",
            dependencies: ["RecoveryEngine", "NetGuardCore"],
            path: "tests/RecoveryEngineTests"
        ),
        .testTarget(
            name: "NetworkEngineTests",
            dependencies: ["NetworkEngine", "RecoveryEngine", "NetGuardCore"],
            path: "tests/NetworkEngineTests"
        )
    ]
)
