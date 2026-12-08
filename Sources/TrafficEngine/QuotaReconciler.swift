import Foundation
import NetGuardCore

public enum QuotaAlertLevel: String, Codable, Sendable, Equatable {
    case normal
    case warning70
    case strongWarning85
    case critical95
    case unknown
}

public struct ProviderUsageObservation: Codable, Sendable, Equatable {
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let observedAt: Date?
    public let freshness: DataFreshness

    public var totalBytes: UInt64 { rxBytes &+ txBytes }

    public init(rxBytes: UInt64, txBytes: UInt64, observedAt: Date?, freshness: DataFreshness) {
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.observedAt = observedAt
        self.freshness = freshness
    }
}

public struct DimensionQuotaStatus: Codable, Sendable, Equatable {
    public let limitBytes: UInt64?
    public let localUsedBytes: UInt64
    public let providerUsedBytes: UInt64?
    public let conservativeRemainingBytes: UInt64?
    public let usageRatio: Double?
    public let alertLevel: QuotaAlertLevel
    /// True when local counters are `.stale` (e.g., sleep gap) and no fresh provider supersedes them (R4).
    public let isLowerBoundEstimate: Bool
}

/// Side-by-side reconciliation of local counter estimates and campus provider observations.
/// Never assumes `max()` or summation is authoritative; preserves freshness and discrepancy.
public struct ReconciledQuotaStatus: Codable, Sendable, Equatable {
    public let profileID: String
    public let download: DimensionQuotaStatus
    public let upload: DimensionQuotaStatus
    public let total: DimensionQuotaStatus
    public let localFreshness: DataFreshness
    public let providerFreshness: DataFreshness
    public let overallAlertLevel: QuotaAlertLevel
}

public enum QuotaReconciler {
    public static func reconcile(
        profile: QuotaProfile,
        localRxBytes: UInt64,
        localTxBytes: UInt64,
        localFreshness: DataFreshness,
        provider: ProviderUsageObservation?
    ) -> ReconciledQuotaStatus {
        let providerFreshness = provider?.freshness ?? .unknown
        let trustedProvider: ProviderUsageObservation? = (provider?.freshness == .fresh) ? provider : nil

        let dl = evaluateDimension(
            limit: profile.downloadLimitBytes,
            local: localRxBytes,
            provider: trustedProvider?.rxBytes,
            localFreshness: localFreshness
        )
        let ul = evaluateDimension(
            limit: profile.uploadLimitBytes,
            local: localTxBytes,
            provider: trustedProvider?.txBytes,
            localFreshness: localFreshness
        )
        let total = evaluateDimension(
            limit: profile.totalLimitBytes,
            local: localRxBytes &+ localTxBytes,
            provider: trustedProvider?.totalBytes,
            localFreshness: localFreshness
        )

        let overall = highestSeverity([dl.alertLevel, ul.alertLevel, total.alertLevel])
        return ReconciledQuotaStatus(
            profileID: profile.id,
            download: dl,
            upload: ul,
            total: total,
            localFreshness: localFreshness,
            providerFreshness: providerFreshness,
            overallAlertLevel: overall
        )
    }

    private static func evaluateDimension(
        limit: UInt64?,
        local: UInt64,
        provider: UInt64?,
        localFreshness: DataFreshness
    ) -> DimensionQuotaStatus {
        guard let limit, limit > 0 else {
            return DimensionQuotaStatus(
                limitBytes: nil,
                localUsedBytes: local,
                providerUsedBytes: provider,
                conservativeRemainingBytes: nil,
                usageRatio: nil,
                alertLevel: .normal,
                isLowerBoundEstimate: localFreshness == .stale && provider == nil
            )
        }

        if localFreshness == .unknown && provider == nil {
            return DimensionQuotaStatus(
                limitBytes: limit,
                localUsedBytes: local,
                providerUsedBytes: nil,
                conservativeRemainingBytes: nil,
                usageRatio: nil,
                alertLevel: .unknown,
                isLowerBoundEstimate: false
            )
        }

        let conservativeUsed = max(local, provider ?? 0)
        let remaining = conservativeUsed >= limit ? 0 : (limit - conservativeUsed)
        let ratio = Double(conservativeUsed) / Double(limit)
        let isLowerBound = (localFreshness == .stale) && (provider == nil || local >= (provider ?? 0))

        let level: QuotaAlertLevel
        if ratio >= 0.95 {
            level = .critical95
        } else if ratio >= 0.85 {
            level = .strongWarning85
        } else if ratio >= 0.70 {
            level = .warning70
        } else {
            level = .normal
        }

        return DimensionQuotaStatus(
            limitBytes: limit,
            localUsedBytes: local,
            providerUsedBytes: provider,
            conservativeRemainingBytes: remaining,
            usageRatio: ratio,
            alertLevel: level,
            isLowerBoundEstimate: isLowerBound
        )
    }

    private static func highestSeverity(_ levels: [QuotaAlertLevel]) -> QuotaAlertLevel {
        func rank(_ l: QuotaAlertLevel) -> Int {
            switch l {
            case .normal: return 0
            case .unknown: return 1
            case .warning70: return 2
            case .strongWarning85: return 3
            case .critical95: return 4
            }
        }
        return levels.max(by: { rank($0) < rank($1) }) ?? .normal
    }
}
