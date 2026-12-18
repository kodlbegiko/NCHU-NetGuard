import Foundation

// MARK: - 1. TrafficSnapshot

public enum TrafficSource: String, Codable, Sendable, Equatable {
    case interfaceCounter
    case campusProvider
    case legacyStateFile
}

public struct TrafficSnapshot: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let interfaceName: String
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let capturedAt: Date
    public let monotonicSeconds: Double
    public let source: TrafficSource
    public let freshness: DataFreshness
    public let isVirtual: Bool

    public var totalBytes: UInt64 {
        rxBytes &+ txBytes
    }

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        interfaceName: String,
        rxBytes: UInt64,
        txBytes: UInt64,
        capturedAt: Date,
        monotonicSeconds: Double,
        source: TrafficSource,
        freshness: DataFreshness,
        isVirtual: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.interfaceName = interfaceName
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.capturedAt = capturedAt
        self.monotonicSeconds = monotonicSeconds
        self.source = source
        self.freshness = freshness
        self.isVirtual = isVirtual
    }
}

// MARK: - 2. NetworkSnapshot

public enum ReachabilityState: String, Codable, Sendable, Equatable {
    case reachable
    case degraded
    case offline
    case unknown
}

public struct InterfaceDescriptor: Codable, Sendable, Equatable {
    public let name: String
    public let serviceName: String
    public let ipv4Address: String?
    public let ipv6Address: String?
    public let isWifi: Bool
    public let isUp: Bool

    public init(
        name: String,
        serviceName: String,
        ipv4Address: String? = nil,
        ipv6Address: String? = nil,
        isWifi: Bool,
        isUp: Bool
    ) {
        self.name = name
        self.serviceName = serviceName
        self.ipv4Address = ipv4Address
        self.ipv6Address = ipv6Address
        self.isWifi = isWifi
        self.isUp = isUp
    }
}

public struct NetworkSnapshot: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let capturedAt: Date
    public let primaryInterface: String?
    public let interfaces: [InterfaceDescriptor]
    public let defaultGatewayIPv4: String?
    public let dnsServers: [String]
    public let hasActiveVPN: Bool
    public let reachability: ReachabilityState

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        capturedAt: Date,
        primaryInterface: String?,
        interfaces: [InterfaceDescriptor],
        defaultGatewayIPv4: String?,
        dnsServers: [String],
        hasActiveVPN: Bool,
        reachability: ReachabilityState
    ) {
        self.schemaVersion = schemaVersion
        self.capturedAt = capturedAt
        self.primaryInterface = primaryInterface
        self.interfaces = interfaces
        self.defaultGatewayIPv4 = defaultGatewayIPv4
        self.dnsServers = dnsServers
        self.hasActiveVPN = hasActiveVPN
        self.reachability = reachability
    }
}

// MARK: - 3. QuotaProfile

public enum QuotaScope: String, Codable, Sendable, Equatable {
    case dormWired
    case campusWifi
    case externalUnmetered
    case unclassified
}

public struct QuotaProfile: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let name: String
    public let scope: QuotaScope
    /// Stored in exact integer bytes (NG-012). `nil` means unmetered.
    public let downloadLimitBytes: UInt64?
    public let uploadLimitBytes: UInt64?
    public let totalLimitBytes: UInt64?
    /// Local ledger rollover boundary (local midnight = 0). Distinct from campus throttle-lift window.
    public let resetHourLocal: Int
    public let policySourceURL: String?
    public let policyVerifiedAt: Date?
    /// Human-readable source/scope disclosure (e.g. conservative default vs dorm-specific rule revision).
    public let policyNote: String?
    /// Campus throttle-lift schedule if documented separately from confirmed counter reset time.
    public let throttleLiftHintLocal: String?

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        name: String,
        scope: QuotaScope,
        downloadLimitBytes: UInt64?,
        uploadLimitBytes: UInt64?,
        totalLimitBytes: UInt64?,
        resetHourLocal: Int = 0,
        policySourceURL: String? = nil,
        policyVerifiedAt: Date? = nil,
        policyNote: String? = nil,
        throttleLiftHintLocal: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.scope = scope
        self.downloadLimitBytes = downloadLimitBytes
        self.uploadLimitBytes = uploadLimitBytes
        self.totalLimitBytes = totalLimitBytes
        self.resetHourLocal = resetHourLocal
        self.policySourceURL = policySourceURL
        self.policyVerifiedAt = policyVerifiedAt
        self.policyNote = policyNote
        self.throttleLiftHintLocal = throttleLiftHintLocal
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.scope = try c.decode(QuotaScope.self, forKey: .scope)
        self.downloadLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .downloadLimitBytes)
        self.uploadLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .uploadLimitBytes)
        self.totalLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .totalLimitBytes)
        self.resetHourLocal = try c.decodeIfPresent(Int.self, forKey: .resetHourLocal) ?? 0
        self.policySourceURL = try c.decodeIfPresent(String.self, forKey: .policySourceURL)
        self.policyVerifiedAt = try c.decodeIfPresent(Date.self, forKey: .policyVerifiedAt)
        self.policyNote = try c.decodeIfPresent(String.self, forKey: .policyNote)
        self.throttleLiftHintLocal = try c.decodeIfPresent(String.self, forKey: .throttleLiftHintLocal)
    }

    /// Binary IEC GiB (`1024^3 = 1_073_741_824`), empirically verified against live NCHU Top 1000
    /// rows (e.g. `12.01 GB + 826.78 MB = 12.82 GB` on 2026-12-18; NG-012).
    public static let bytesPerBinaryGiB: UInt64 = 1_073_741_824
    /// Legacy decimal SI GB constant kept for source compatibility; NCHU baselines use `bytesPerBinaryGiB`.
    public static let bytesPerDecimalGB: UInt64 = 1_000_000_000

    /// Conservative reminder baseline (7 GiB DL / 4 GiB UL per 2023 NCHU CC announcement, binary 1024-based
    /// matching live NCHU Top 1000 table arithmetic).
    /// Note: NCHU Dorm 2 Rules Art. 26 (rev. 115/06/25) specify 8 GB IN / 5 GB OUT with throttle lifted at 05:00;
    /// local ledger rolls over at 00:00 local midnight, and 05:00 throttle lift is NOT confirmed as counter reset.
    public static let nchuDormWiredBaseline = QuotaProfile(
        id: "nchu-dorm-wired",
        name: "NCHU Dorm Wired (Conservative 7 GiB DL / 4 GiB UL reminder)",
        scope: .dormWired,
        downloadLimitBytes: 7 * bytesPerBinaryGiB,
        uploadLimitBytes: 4 * bytesPerBinaryGiB,
        totalLimitBytes: 11 * bytesPerBinaryGiB,
        resetHourLocal: 0,
        policySourceURL: "https://cc.nchu.edu.tw/p/406-1000-788,r36.php?Lang=zh-tw",
        policyVerifiedAt: nil,
        policyNote: "Conservative 7/4 GiB reminder (2023 NCHU CC notice; 1024-based unit empirically verified on Top 1000). NCHU Dorm 2 Art. 26 (115/06/25) lists 8/5 GB; confirm your dorm's current rule.",
        throttleLiftHintLocal: "05:00 throttle lift per Dorm 2 Art. 26 (local ledger rolls over at 00:00; campus counter reset hour unconfirmed)"
    )

    public static let nchuCampusWifiBaseline = QuotaProfile(
        id: "nchu-campus-wifi",
        name: "NCHU Campus Wi-Fi (15 GiB total / 10 GiB DL / 5 GiB UL)",
        scope: .campusWifi,
        downloadLimitBytes: 10 * bytesPerBinaryGiB,
        uploadLimitBytes: 5 * bytesPerBinaryGiB,
        totalLimitBytes: 15 * bytesPerBinaryGiB,
        resetHourLocal: 0,
        policySourceURL: "https://cc.nchu.edu.tw/network-c/wireless_roaming.html",
        policyVerifiedAt: nil,
        policyNote: "Local reminder baseline (1024-based GiB); eduroam/TANetRoaming are cross-campus SSIDs and require NCHU network corroboration.",
        throttleLiftHintLocal: nil
    )
}

// MARK: - 4. PolicyDecision

public enum DecisionSeverity: String, Codable, Sendable, Equatable {
    case info
    case warning
    case critical
}

public struct PolicyDecision: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let decidedAt: Date
    public let severity: DecisionSeverity
    public let actionKind: NetworkActionKind
    public let reason: String
    public let priority: Int
    public let requiresAuthorization: Bool
    public let dryRunOnly: Bool

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        decidedAt: Date,
        severity: DecisionSeverity,
        actionKind: NetworkActionKind,
        reason: String,
        priority: Int,
        requiresAuthorization: Bool = true,
        dryRunOnly: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.decidedAt = decidedAt
        self.severity = severity
        self.actionKind = actionKind
        self.reason = reason
        self.priority = priority
        self.requiresAuthorization = requiresAuthorization
        self.dryRunOnly = dryRunOnly
    }
}

// MARK: - 5. NetworkAction

/// Allowlisted network mutations only; arbitrary shell commands are forbidden.
public enum NetworkActionKind: String, Codable, Sendable, Equatable {
    case noOp
    case notifyOnly
    case reorderServices
    case setAdditionalRoutes
    case clearAdditionalRoutes
    case enableService
    case rollbackSnapshot
}

public struct NetworkAction: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let kind: NetworkActionKind
    public let targetService: String?
    public let preconditions: [String]
    public let postconditions: [String]

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        kind: NetworkActionKind,
        targetService: String? = nil,
        preconditions: [String] = [],
        postconditions: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.kind = kind
        self.targetService = targetService
        self.preconditions = preconditions
        self.postconditions = postconditions
    }
}

// MARK: - 6. RecoverySnapshot

public struct RecoverySnapshot: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let transactionID: String
    public let capturedAt: Date
    public let owner: String
    public let serviceOrder: [String]
    public let additionalRoutesByService: [String: [String]]
    /// Network services that were disabled (`*`-prefixed) before mutation so rollback restores enabled/disabled state (R4).
    public let disabledServices: [String]
    public let verified: Bool

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        transactionID: String,
        capturedAt: Date,
        owner: String,
        serviceOrder: [String],
        additionalRoutesByService: [String: [String]],
        disabledServices: [String] = [],
        verified: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.transactionID = transactionID
        self.capturedAt = capturedAt
        self.owner = owner
        self.serviceOrder = serviceOrder
        self.additionalRoutesByService = additionalRoutesByService
        self.disabledServices = disabledServices
        self.verified = verified
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, transactionID, capturedAt, owner, serviceOrder, additionalRoutesByService, disabledServices, verified
    }

    /// Backward-compatible decoder: old snapshots without `disabledServices` decode cleanly as `[]` (N1).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        self.transactionID = try c.decode(String.self, forKey: .transactionID)
        self.capturedAt = try c.decode(Date.self, forKey: .capturedAt)
        self.owner = try c.decode(String.self, forKey: .owner)
        self.serviceOrder = try c.decode([String].self, forKey: .serviceOrder)
        self.additionalRoutesByService = try c.decode([String: [String]].self, forKey: .additionalRoutesByService)
        self.disabledServices = try c.decodeIfPresent([String].self, forKey: .disabledServices) ?? []
        self.verified = try c.decode(Bool.self, forKey: .verified)
    }
}

// MARK: - 7. ProtectedWorkflow

public struct ProtectedWorkflow: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let name: String
    public let matchKeywords: [String]
    public let optIn: Bool
    public let expiresAt: Date?
    public let allowDeferNonEssential: Bool

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        name: String,
        matchKeywords: [String],
        optIn: Bool = false,
        expiresAt: Date? = nil,
        allowDeferNonEssential: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.matchKeywords = matchKeywords
        self.optIn = optIn
        self.expiresAt = expiresAt
        self.allowDeferNonEssential = allowDeferNonEssential
    }

    public func isActive(at now: Date) -> Bool {
        guard optIn else { return false }
        if let expiresAt, now >= expiresAt {
            return false
        }
        return true
    }
}

// MARK: - 8. EventRecord

public enum EventCategory: String, Codable, Sendable, Equatable {
    case traffic
    case network
    case policy
    case security
    case recovery
    case workflow
}

public enum EventOutcome: String, Codable, Sendable, Equatable {
    case observed
    case succeeded
    case deferred
    case rolledBack
    case failed
    case unknown
}

public struct EventRecord: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let timestamp: Date
    public let category: EventCategory
    public let reason: String
    public let outcome: EventOutcome
    public let redacted: Bool
    public let metadata: [String: String]

    public init(
        schemaVersion: String = NetGuardSchema.currentVersion,
        id: String,
        timestamp: Date,
        category: EventCategory,
        reason: String,
        outcome: EventOutcome,
        redacted: Bool = true,
        metadata: [String: String] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.reason = reason
        self.outcome = outcome
        self.redacted = redacted
        self.metadata = metadata
    }
}
