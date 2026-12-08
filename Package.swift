// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NCHUNetGuard",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "NetGuardCore", targets: ["NetGuardCore"]),
        .library(name: "TrafficEngine", targets: ["TrafficEngine"]),
        .library(name: "RecoveryEngine", targets: ["RecoveryEngine"]),
        .library(name: "NetworkEngine", targets: ["NetworkEngine"]),
        .library(name: "PolicyEngine", targets: ["PolicyEngine"]),
        .library(name: "PredictionEngine", targets: ["PredictionEngine"]),
        .library(name: "WorkflowGuard", targets: ["WorkflowGuard"]),
        .library(name: "PowerGuard", targets: ["PowerGuard"]),
        .library(name: "DataStore", targets: ["DataStore"]),
        .library(name: "NCHUCampusProvider", targets: ["NCHUCampusProvider"]),
        .library(name: "AppMonitor", targets: ["AppMonitor"]),
        .library(name: "Diagnostics", targets: ["Diagnostics"]),
        .library(name: "PlatformAdapters", targets: ["PlatformAdapters"]),
        .executable(name: "netguard-cli", targets: ["NetGuardCLI"]),
        .executable(name: "NetGuardApp", targets: ["NetGuardApp"])
    ],
    targets: [
        // Core & R4.1–R4.2
        .target(name: "NetGuardCore", path: "Sources/NetGuardCore"),
        .target(name: "TrafficEngine", dependencies: ["NetGuardCore"], path: "Sources/TrafficEngine"),
        .target(name: "RecoveryEngine", dependencies: ["NetGuardCore"], path: "Sources/RecoveryEngine"),
        .target(name: "NetworkEngine", dependencies: ["NetGuardCore", "RecoveryEngine"], path: "Sources/NetworkEngine"),

        // R4.4 Automation
        .target(name: "PolicyEngine", dependencies: ["NetGuardCore", "TrafficEngine"], path: "Sources/PolicyEngine"),
        .target(name: "PredictionEngine", dependencies: ["NetGuardCore"], path: "Sources/PredictionEngine"),
        .target(name: "WorkflowGuard", dependencies: ["NetGuardCore"], path: "Sources/WorkflowGuard"),
        .target(name: "PowerGuard", dependencies: ["NetGuardCore"], path: "Sources/PowerGuard"),

        // R4.5 Observability
        .target(
            name: "DataStore",
            dependencies: ["NetGuardCore", "TrafficEngine"],
            path: "Sources/DataStore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "NCHUCampusProvider", dependencies: ["NetGuardCore", "TrafficEngine"], path: "Sources/CampusProviders/NCHU"),
        .target(name: "AppMonitor", dependencies: ["NetGuardCore"], path: "Sources/AppMonitor"),
        .target(name: "Diagnostics", dependencies: ["NetGuardCore", "TrafficEngine", "RecoveryEngine"], path: "Sources/Diagnostics"),
        .target(name: "PlatformAdapters", dependencies: ["NetGuardCore", "RecoveryEngine"], path: "Sources/PlatformAdapters"),

        // R4.3 Apps
        .executableTarget(
            name: "NetGuardCLI",
            dependencies: ["NetGuardCore", "TrafficEngine", "RecoveryEngine", "Diagnostics"],
            path: "Apps/NetGuardCLI"
        ),
        .executableTarget(
            name: "NetGuardApp",
            dependencies: [
                "NetGuardCore",
                "TrafficEngine",
                "RecoveryEngine",
                "NetworkEngine",
                "PolicyEngine",
                "PredictionEngine",
                "WorkflowGuard",
                "PowerGuard",
                "DataStore",
                "NCHUCampusProvider",
                "AppMonitor",
                "Diagnostics",
                "PlatformAdapters"
            ],
            path: "Apps/NetGuardApp",
            exclude: ["Info.plist"]
        ),

        // Tests
        .testTarget(name: "NetGuardCoreTests", dependencies: ["NetGuardCore"], path: "tests/NetGuardCoreTests"),
        .testTarget(name: "TrafficEngineTests", dependencies: ["TrafficEngine", "NetGuardCore"], path: "tests/TrafficEngineTests"),
        .testTarget(name: "RecoveryEngineTests", dependencies: ["RecoveryEngine", "PlatformAdapters", "NetGuardCore"], path: "tests/RecoveryEngineTests"),
        .testTarget(name: "NetworkEngineTests", dependencies: ["NetworkEngine", "RecoveryEngine", "NetGuardCore"], path: "tests/NetworkEngineTests"),
        .testTarget(
            name: "AutomationTests",
            dependencies: ["PolicyEngine", "PredictionEngine", "WorkflowGuard", "PowerGuard", "TrafficEngine", "NetGuardCore"],
            path: "tests/AutomationTests"
        ),
        .testTarget(
            name: "ObservabilityTests",
            dependencies: ["DataStore", "NCHUCampusProvider", "AppMonitor", "Diagnostics", "TrafficEngine", "RecoveryEngine", "NetGuardCore"],
            path: "tests/ObservabilityTests"
        )
    ]
)
