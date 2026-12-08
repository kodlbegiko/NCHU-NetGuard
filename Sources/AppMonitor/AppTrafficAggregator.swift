import Foundation
import NetGuardCore

public enum AttributionConfidence: String, Codable, Sendable, Equatable {
    case high
    case medium
    case low
}

public struct AppTrafficAttribution: Codable, Sendable, Equatable {
    public let appName: String
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let confidence: AttributionConfidence

    public var totalBytes: UInt64 { rxBytes &+ txBytes }
}

public struct AppTrafficSummary: Codable, Sendable, Equatable {
    public let topApps: [AppTrafficAttribution]
    public let attributedTotalBytes: UInt64
    /// Bytes observed on physical interfaces that could not be attributed to a known process.
    public let unattributedBytes: UInt64
}

/// Parses `nettop -P -L 1 -J bytes_in,bytes_out` output with helper grouping
/// and an explicit `unattributedBytes` bucket (ROADMAP R4.5).
public enum AppTrafficAggregator {
    public static func aggregate(
        nettopCSV: String,
        physicalTotalBytes: UInt64,
        minThresholdBytes: UInt64 = 51_200,
        limit: Int = 10
    ) -> AppTrafficSummary {
        var map: [String: (rx: UInt64, tx: UInt64)] = [:]

        for line in nettopCSV.components(separatedBy: .newlines) {
            let parts = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3,
                  let rx = UInt64(parts[1]),
                  let tx = UInt64(parts[2]) else { continue }

            let normalized = normalizeProcessName(parts[0])
            guard !normalized.isEmpty else { continue }
            var current = map[normalized] ?? (0, 0)
            current.rx &+= rx
            current.tx &+= tx
            map[normalized] = current
        }

        let filtered = map
            .filter { ($0.value.rx &+ $0.value.tx) >= minThresholdBytes }
            .map { (name, val) in
                AppTrafficAttribution(
                    appName: name,
                    rxBytes: val.rx,
                    txBytes: val.tx,
                    confidence: confidenceFor(appName: name)
                )
            }
            .sorted { $0.totalBytes > $1.totalBytes }

        let attributedTotal = filtered.reduce(UInt64(0)) { $0 &+ $1.totalBytes }
        let unattributed = physicalTotalBytes > attributedTotal ? (physicalTotalBytes - attributedTotal) : 0

        return AppTrafficSummary(
            topApps: Array(filtered.prefix(limit)),
            attributedTotalBytes: attributedTotal,
            unattributedBytes: unattributed
        )
    }

    private static func normalizeProcessName(_ raw: String) -> String {
        var name = raw
        if let dotIdx = name.lastIndex(of: ".") {
            let suffix = name[name.index(after: dotIdx)...]
            if Int(suffix) != nil {
                name = String(name[..<dotIdx])
            }
        }
        if name.hasPrefix("Google Chrome") { return "Google Chrome" }
        if name.hasPrefix("Antigravity") { return "Antigravity IDE" }
        if name.hasPrefix("Code Helper") || name.hasPrefix("Electron") { return "VS Code / Electron" }
        return name
    }

    private static func confidenceFor(appName: String) -> AttributionConfidence {
        if appName == "kernel_task" || appName == "mDNSResponder" || appName.contains("Helper") {
            return .low
        }
        if appName == "Google Chrome" || appName == "VS Code / Electron" {
            return .medium
        }
        return .high
    }
}
