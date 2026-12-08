import Foundation
import NetGuardCore
import Observation
import RecoveryEngine
import TrafficEngine

@Observable
@MainActor
public final class NetGuardViewModel {
    private let tracker = InterfaceCounterTracker()
    private var timerTask: Task<Void, Never>?

    public var quotaProfile: QuotaProfile = .nchuDormWiredBaseline
    public var interfaceSummaries: [InterfaceDailySummary] = []
    public var archivedDays: [DailyTrafficArchive] = []
    public var physicalRxBytes: UInt64 = 0
    public var physicalTxBytes: UInt64 = 0
    public var physicalRxRate: Double = 0
    public var physicalTxRate: Double = 0
    public var reconciledQuota: ReconciledQuotaStatus?
    public var lastUpdatedAt: Date?

    // Opt-in automation flags (all default OFF per R4.0/R4.3 safety invariants)
    public var dryRunOnly: Bool = true
    public var autoFailoverEnabled: Bool = false
    public var splitRoutingEnabled: Bool = false
    public var lidGuardEnabled: Bool = false
    public var p2pAutoTerminateEnabled: Bool = false

    // Opt-in protected workflows
    public var protectedWorkflows: [ProtectedWorkflow] = [
        ProtectedWorkflow(id: "wf-dev", name: "Developer & AI Agents (Codex / VS Code / Git / SSH)", matchKeywords: ["codex", "antigravity", "code", "git", "ssh"], optIn: false)
    ]

    // Diagnostics & Safe Mode state
    public var hasPendingRecoverySnapshot: Bool = false
    public var eventLog: [EventRecord] = []

    public init() {
        refreshNow()
        startPolling()
    }

    public func startPolling() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                self?.refreshNow()
            }
        }
    }

    public func refreshNow() {
        let samples = SystemInterfaceReader.readAll()
        if let archived = tracker.ingest(samples) {
            archivedDays.insert(archived, at: 0)
            eventLog.insert(
                EventRecord(
                    id: UUID().uuidString,
                    timestamp: Date(),
                    category: .traffic,
                    reason: "Rolled over daily archive for \(archived.dateKey)",
                    outcome: .succeeded
                ),
                at: 0
            )
        }

        let summaries = tracker.summaries().values.sorted { lhs, rhs in
            if lhs.kind.isCountedInPhysicalTotal != rhs.kind.isCountedInPhysicalTotal {
                return lhs.kind.isCountedInPhysicalTotal
            }
            return lhs.interfaceName < rhs.interfaceName
        }
        interfaceSummaries = summaries

        let totals = tracker.physicalTotals()
        physicalRxBytes = totals.rxBytes
        physicalTxBytes = totals.txBytes
        physicalRxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.rxBytesPerSec }
        physicalTxRate = summaries.filter { $0.kind.isCountedInPhysicalTotal }.reduce(0) { $0 + $1.txBytesPerSec }

        let localFreshness: DataFreshness = summaries.contains(where: { $0.kind.isCountedInPhysicalTotal && $0.freshness == .stale })
            ? .stale
            : (summaries.isEmpty ? .unknown : .fresh)

        reconciledQuota = QuotaReconciler.reconcile(
            profile: quotaProfile,
            localRxBytes: physicalRxBytes,
            localTxBytes: physicalTxBytes,
            localFreshness: localFreshness,
            provider: nil // Campus provider stays `unknown` until explicitly verified
        )

        let snapPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".nchu_network_snapshot.json").path
        hasPendingRecoverySnapshot = FileManager.default.fileExists(atPath: snapPath)
        lastUpdatedAt = Date()
    }

    public func toggleWorkflow(id: String) {
        guard let idx = protectedWorkflows.firstIndex(where: { $0.id == id }) else { return }
        let old = protectedWorkflows[idx]
        protectedWorkflows[idx] = ProtectedWorkflow(
            id: old.id,
            name: old.name,
            matchKeywords: old.matchKeywords,
            optIn: !old.optIn,
            expiresAt: old.expiresAt,
            allowDeferNonEssential: old.allowDeferNonEssential
        )
    }

    public var menuBarTitle: String {
        if let dlRem = reconciledQuota?.download.conservativeRemainingBytes {
            return String(format: "%.2fG", Double(dlRem) / 1_073_741_824.0)
        }
        return "NetGuard"
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 {
            return String(format: "%.2f GiB", b / 1_073_741_824)
        } else if b >= 1_048_576 {
            return String(format: "%.1f MiB", b / 1_048_576)
        } else if b >= 1024 {
            return String(format: "%.0f KiB", b / 1024)
        } else {
            return "\(bytes) B"
        }
    }

    public static func formatRate(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 {
            return String(format: "%.1f MiB/s", bytesPerSec / 1_048_576)
        } else if bytesPerSec >= 1024 {
            return String(format: "%.0f KiB/s", bytesPerSec / 1024)
        } else {
            return String(format: "%.0f B/s", bytesPerSec)
        }
    }
}
