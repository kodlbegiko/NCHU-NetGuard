import Foundation
import NetGuardCore

public enum QuotaAlertLevel: String, Codable, Sendable, Equatable {
    case normal
    case warning70
    case strongWarning85
    case critical95
    case unknown
}

/// Distinguishes exact campus measurement from "table parsed cleanly but IP not listed" and "unavailable".
/// Being absent from Top 1000 does NOT prove 0 GB usage or safe quota when local data is unknown/stale.
public enum ProviderListingState: String, Codable, Sendable, Equatable {
    case exact
    case notListed
    case unavailable
}

public struct ProviderUsageObservation: Codable, Sendable, Equatable {
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let observedAt: Date?
    public let freshness: DataFreshness
    public let listingState: ProviderListingState

    public var totalBytes: UInt64 { rxBytes &+ txBytes }

    public init(
        rxBytes: UInt64,
        txBytes: UInt64,
        observedAt: Date?,
        freshness: DataFreshness,
        listingState: ProviderListingState? = nil
    ) {
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.observedAt = observedAt
        self.freshness = freshness
        if let listingState {
            self.listingState = listingState
        } else {
            self.listingState = (freshness == .fresh) ? .exact : .unavailable
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.rxBytes = try c.decode(UInt64.self, forKey: .rxBytes)
        self.txBytes = try c.decode(UInt64.self, forKey: .txBytes)
        self.observedAt = try c.decodeIfPresent(Date.self, forKey: .observedAt)
        let f = try c.decode(DataFreshness.self, forKey: .freshness)
        self.freshness = f
        self.listingState = try c.decodeIfPresent(ProviderListingState.self, forKey: .listingState)
            ?? (f == .fresh ? .exact : .unavailable)
    }
}

public struct DimensionQuotaStatus: Codable, Sendable, Equatable {
    public let limitBytes: UInt64?
    public let localUsedBytes: UInt64
    public let providerUsedBytes: UInt64?
    public let conservativeRemainingBytes: UInt64?
    public let usageRatio: Double?
    public let alertLevel: QuotaAlertLevel
    /// True when local counters are `.stale` (e.g., sleep gap) and no fresh exact provider supersedes them (R4).
    public let isLowerBoundEstimate: Bool

    public init(
        limitBytes: UInt64?,
        localUsedBytes: UInt64,
        providerUsedBytes: UInt64?,
        conservativeRemainingBytes: UInt64?,
        usageRatio: Double?,
        alertLevel: QuotaAlertLevel,
        isLowerBoundEstimate: Bool = false
    ) {
        self.limitBytes = limitBytes
        self.localUsedBytes = localUsedBytes
        self.providerUsedBytes = providerUsedBytes
        self.conservativeRemainingBytes = conservativeRemainingBytes
        self.usageRatio = usageRatio
        self.alertLevel = alertLevel
        self.isLowerBoundEstimate = isLowerBoundEstimate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.limitBytes = try c.decodeIfPresent(UInt64.self, forKey: .limitBytes)
        self.localUsedBytes = try c.decode(UInt64.self, forKey: .localUsedBytes)
        self.providerUsedBytes = try c.decodeIfPresent(UInt64.self, forKey: .providerUsedBytes)
        self.conservativeRemainingBytes = try c.decodeIfPresent(UInt64.self, forKey: .conservativeRemainingBytes)
        self.usageRatio = try c.decodeIfPresent(Double.self, forKey: .usageRatio)
        self.alertLevel = try c.decode(QuotaAlertLevel.self, forKey: .alertLevel)
        self.isLowerBoundEstimate = try c.decodeIfPresent(Bool.self, forKey: .isLowerBoundEstimate) ?? false
    }
}

/// Side-by-side reconciliation of local counter estimates and campus provider observations.
/// Never assumes `max()` or summation is authoritative; preserves freshness, listing state, and discrepancy.
public struct ReconciledQuotaStatus: Codable, Sendable, Equatable {
    public let profileID: String
    public let download: DimensionQuotaStatus
    public let upload: DimensionQuotaStatus
    public let total: DimensionQuotaStatus
    public let localFreshness: DataFreshness
    public let providerFreshness: DataFreshness
    public let providerListingState: ProviderListingState
    public let overallAlertLevel: QuotaAlertLevel

    public init(
        profileID: String,
        download: DimensionQuotaStatus,
        upload: DimensionQuotaStatus,
        total: DimensionQuotaStatus,
        localFreshness: DataFreshness,
        providerFreshness: DataFreshness,
        providerListingState: ProviderListingState = .unavailable,
        overallAlertLevel: QuotaAlertLevel
    ) {
        self.profileID = profileID
        self.download = download
        self.upload = upload
        self.total = total
        self.localFreshness = localFreshness
        self.providerFreshness = providerFreshness
        self.providerListingState = providerListingState
        self.overallAlertLevel = overallAlertLevel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.profileID = try c.decode(String.self, forKey: .profileID)
        self.download = try c.decode(DimensionQuotaStatus.self, forKey: .download)
        self.upload = try c.decode(DimensionQuotaStatus.self, forKey: .upload)
        self.total = try c.decode(DimensionQuotaStatus.self, forKey: .total)
        self.localFreshness = try c.decode(DataFreshness.self, forKey: .localFreshness)
        let pf = try c.decode(DataFreshness.self, forKey: .providerFreshness)
        self.providerFreshness = pf
        self.providerListingState = try c.decodeIfPresent(ProviderListingState.self, forKey: .providerListingState)
            ?? (pf == .fresh ? .exact : .unavailable)
        self.overallAlertLevel = try c.decode(QuotaAlertLevel.self, forKey: .overallAlertLevel)
    }
}

public enum QuotaReconciler {
    public static func reconcile(
        profile: QuotaProfile,
        localRxBytes: UInt64,
        localTxBytes: UInt64,
        localFreshness: DataFreshness,
        provider: ProviderUsageObservation?,
        providerComparisonVerified: Bool = false
    ) -> ReconciledQuotaStatus {
        let providerFreshness = provider?.freshness ?? .unknown
        let providerListingState = provider?.listingState ?? .unavailable
        // A recognized row can be displayed as an observation without verifying that
        // its identity, measurement window and byte boundary match the local ledger.
        let trustedProvider: ProviderUsageObservation? =
            (providerComparisonVerified && provider?.freshness == .fresh && provider?.listingState == .exact) ? provider : nil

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
            providerListingState: providerListingState,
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
        } else if isLowerBound {
            // M2: Stale local counters under 70% are only a lower bound; never claim green `.normal`
            level = .unknown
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
