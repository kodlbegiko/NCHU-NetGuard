import Foundation
import NetGuardCore
import TrafficEngine

public struct TimeWindow: Codable, Sendable, Equatable {
    public let startHour: Int // 0...23
    public let endHour: Int   // 0...23 (exclusive; supports overnight e.g. 23 -> 6)

    public init(startHour: Int, endHour: Int) {
        self.startHour = max(0, min(23, startHour))
        self.endHour = max(0, min(23, endHour))
    }

    public func contains(hour: Int) -> Bool {
        if startHour == endHour { return true }
        if startHour < endHour {
            return hour >= startHour && hour < endHour
        } else {
            return hour >= startHour || hour < endHour
        }
    }
}

public struct PolicyRule: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let name: String
    public let priority: Int
    public let enabled: Bool
    public let minQuotaUsageRatio: Double
    public let timeWindow: TimeWindow?
    public let actionKind: NetworkActionKind
    public let requiresAuthorization: Bool
    public let isMandatory: Bool

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        name: String,
        priority: Int,
        enabled: Bool = true,
        minQuotaUsageRatio: Double,
        timeWindow: TimeWindow? = nil,
        actionKind: NetworkActionKind,
        requiresAuthorization: Bool = true,
        isMandatory: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.priority = priority
        self.enabled = enabled
        self.minQuotaUsageRatio = minQuotaUsageRatio
        self.timeWindow = timeWindow
        self.actionKind = actionKind
        self.requiresAuthorization = requiresAuthorization
        self.isMandatory = isMandatory
    }
}

/// Deterministic policy engine with priority-based conflict resolution, time windows,
/// workflow deferral respect, and dry-run support (ROADMAP R4.4).
public enum PolicyEvaluator {
    public static func evaluate(
        rules: [PolicyRule],
        quotaStatus: ReconciledQuotaStatus,
        activeWorkflows: [ProtectedWorkflow],
        at now: Date,
        calendar: Calendar = .current,
        dryRunOnly: Bool = true
    ) -> PolicyDecision {
        let hour = calendar.component(.hour, from: now)
        let peakRatio = [
            quotaStatus.download.usageRatio,
            quotaStatus.upload.usageRatio,
            quotaStatus.total.usageRatio
        ].compactMap { $0 }.max() ?? 0.0

        // Filter matching enabled rules and resolve conflicts deterministically by highest priority, then id.
        let matching = rules
            .filter { rule in
                guard rule.enabled else { return false }
                guard peakRatio >= rule.minQuotaUsageRatio else { return false }
                if let window = rule.timeWindow, !window.contains(hour: hour) {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                return lhs.id < rhs.id
            }

        guard let winner = matching.first else {
            return PolicyDecision(
                id: UUID().uuidString,
                decidedAt: now,
                severity: .info,
                actionKind: .noOp,
                reason: String(format: "No policy rule matched (peak usage %.1f%%)", peakRatio * 100),
                priority: 0,
                requiresAuthorization: false,
                dryRunOnly: dryRunOnly
            )
        }

        // Non-mandatory mutating rules defer to active opt-in ProtectedWorkflows.
        let isMutating = winner.actionKind != .noOp && winner.actionKind != .notifyOnly
        if isMutating && !winner.isMandatory,
           let wf = activeWorkflows.first(where: { $0.isActive(at: now) && $0.allowDeferNonEssential }) {
            return PolicyDecision(
                id: UUID().uuidString,
                decidedAt: now,
                severity: .warning,
                actionKind: .notifyOnly,
                reason: "Rule '\(winner.name)' deferred by protected workflow '\(wf.name)'",
                priority: winner.priority,
                requiresAuthorization: false,
                dryRunOnly: true
            )
        }

        let severity: DecisionSeverity = peakRatio >= 0.95 ? .critical : (peakRatio >= 0.85 ? .warning : .info)
        return PolicyDecision(
            id: UUID().uuidString,
            decidedAt: now,
            severity: severity,
            actionKind: winner.actionKind,
            reason: String(format: "Matched rule '%@' (priority %d, peak usage %.1f%%)", winner.name, winner.priority, peakRatio * 100),
            priority: winner.priority,
            requiresAuthorization: winner.requiresAuthorization,
            dryRunOnly: dryRunOnly
        )
    }
}
