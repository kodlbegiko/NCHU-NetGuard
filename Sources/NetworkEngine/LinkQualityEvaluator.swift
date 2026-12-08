import Foundation
import NetGuardCore

/// Bounded network quality probe observation for a single interface.
public struct LinkProbeSample: Codable, Sendable, Equatable {
    public let interfaceName: String
    public let reachable: Bool
    public let latencyMs: Double?
    public let packetLossRatio: Double // 0.0 ... 1.0
    public let probeBytesUsed: UInt64
    public let sampledAt: Date

    public init(
        interfaceName: String,
        reachable: Bool,
        latencyMs: Double?,
        packetLossRatio: Double,
        probeBytesUsed: UInt64 = 0,
        sampledAt: Date
    ) {
        self.interfaceName = interfaceName
        self.reachable = reachable
        self.latencyMs = latencyMs
        self.packetLossRatio = min(max(packetLossRatio, 0.0), 1.0)
        self.probeBytesUsed = probeBytesUsed
        self.sampledAt = sampledAt
    }
}

public struct LinkQualityScore: Codable, Sendable, Equatable {
    public let interfaceName: String
    /// Deterministic quality score in 0...100 (higher is better).
    public let score: Int
    public let reachability: ReachabilityState
    public let reason: String
}

/// Evaluates link quality with hysteresis and cooldown to prevent interface flapping (ROADMAP §6).
public struct LinkQualityEvaluator: Sendable {
    public let requiredConsecutiveFailures: Int
    public let cooldownSeconds: TimeInterval
    public let degradedLatencyThresholdMs: Double
    public let degradedLossThreshold: Double

    private var failureStreaks: [String: Int] = [:]
    private var lastSwitchAt: Date?

    public init(
        requiredConsecutiveFailures: Int = 3,
        cooldownSeconds: TimeInterval = 180.0,
        degradedLatencyThresholdMs: Double = 150.0,
        degradedLossThreshold: Double = 0.20
    ) {
        self.requiredConsecutiveFailures = max(1, requiredConsecutiveFailures)
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.degradedLatencyThresholdMs = degradedLatencyThresholdMs
        self.degradedLossThreshold = degradedLossThreshold
    }

    public func score(_ sample: LinkProbeSample) -> LinkQualityScore {
        guard sample.reachable else {
            return LinkQualityScore(
                interfaceName: sample.interfaceName,
                score: 0,
                reachability: .offline,
                reason: "Probe unreachable"
            )
        }

        let latency = sample.latencyMs ?? 500.0
        let lossPenalty = Int((sample.packetLossRatio * 70.0).rounded())
        let latencyPenalty: Int
        if latency <= 20 {
            latencyPenalty = 0
        } else if latency >= 300 {
            latencyPenalty = 40
        } else {
            latencyPenalty = Int(((latency - 20.0) / 280.0 * 40.0).rounded())
        }

        let computed = max(0, min(100, 100 - lossPenalty - latencyPenalty))
        let isDegraded = (latency >= degradedLatencyThresholdMs) || (sample.packetLossRatio >= degradedLossThreshold)
        let state: ReachabilityState = isDegraded ? .degraded : .reachable
        let reason = isDegraded
            ? String(format: "Degraded (latency=%.1fms, loss=%.0f%%)", latency, sample.packetLossRatio * 100)
            : String(format: "Healthy (latency=%.1fms, loss=%.0f%%)", latency, sample.packetLossRatio * 100)

        return LinkQualityScore(
            interfaceName: sample.interfaceName,
            score: computed,
            reachability: state,
            reason: reason
        )
    }

    /// Updates hysteresis state for `primary` and returns whether a failover to `fallback` is justified.
    public mutating func evaluateFailover(
        primary: LinkProbeSample,
        fallback: LinkProbeSample,
        at now: Date
    ) -> PolicyDecision {
        let primaryScore = score(primary)
        let fallbackScore = score(fallback)

        if primaryScore.reachability == .offline || primaryScore.reachability == .degraded {
            failureStreaks[primary.interfaceName, default: 0] += 1
        } else {
            failureStreaks[primary.interfaceName] = 0
        }

        let streak = failureStreaks[primary.interfaceName, default: 0]

        if let lastSwitch = lastSwitchAt, now.timeIntervalSince(lastSwitch) < cooldownSeconds {
            let remaining = Int((cooldownSeconds - now.timeIntervalSince(lastSwitch)).rounded(.up))
            return PolicyDecision(
                id: UUID().uuidString,
                decidedAt: now,
                severity: .info,
                actionKind: .noOp,
                reason: "Failover suppressed by cooldown (\(remaining)s remaining)",
                priority: 1,
                requiresAuthorization: false,
                dryRunOnly: true
            )
        }

        guard streak >= requiredConsecutiveFailures else {
            return PolicyDecision(
                id: UUID().uuidString,
                decidedAt: now,
                severity: streak > 0 ? .warning : .info,
                actionKind: .noOp,
                reason: "Primary \(primary.interfaceName) streak \(streak)/\(requiredConsecutiveFailures) (\(primaryScore.reason))",
                priority: 2,
                requiresAuthorization: false,
                dryRunOnly: true
            )
        }

        guard fallbackScore.reachability == .reachable && fallbackScore.score > primaryScore.score else {
            return PolicyDecision(
                id: UUID().uuidString,
                decidedAt: now,
                severity: .warning,
                actionKind: .notifyOnly,
                reason: "Primary degraded/offline but fallback \(fallback.interfaceName) is not healthier (\(fallbackScore.reason))",
                priority: 5,
                requiresAuthorization: false,
                dryRunOnly: true
            )
        }

        lastSwitchAt = now
        failureStreaks[primary.interfaceName] = 0
        return PolicyDecision(
            id: UUID().uuidString,
            decidedAt: now,
            severity: .critical,
            actionKind: .reorderServices,
            reason: "Primary \(primary.interfaceName) failed \(requiredConsecutiveFailures) consecutive probes; fallback \(fallback.interfaceName) score \(fallbackScore.score) > \(primaryScore.score)",
            priority: 10,
            requiresAuthorization: true,
            dryRunOnly: false
        )
    }
}
