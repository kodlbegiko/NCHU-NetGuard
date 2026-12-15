import Foundation

/// Semantic versions for versioned NetGuardCore contracts (P1-14 namespaced contracts).
public enum NetGuardSchema {
    public static let currentVersion = "1.0"
    public static let trafficSnapshotVersion = "traffic-snapshot/1.0"
    public static let networkSnapshotVersion = "network-snapshot/1.0"
    public static let quotaProfileVersion = "quota-profile/1.0"
    public static let policyDecisionVersion = "policy-decision/1.0"
    public static let networkActionVersion = "network-action/1.0"
    public static let recoverySnapshotVersion = "recovery-snapshot/1.0"
    public static let protectedWorkflowVersion = "protected-workflow/1.0"
    public static let eventRecordVersion = "event-record/1.0"
    public static let interfaceSnapshotCLIVersion = "interface-snapshot/1.0"
}

/// Freshness semantics: never treat stale or failed observations as "safe".
public enum DataFreshness: String, Codable, Sendable, Equatable {
    case fresh
    case stale
    case unknown
}

/// Typed domain errors shared across all NetGuard modules.
public enum NetGuardError: Error, Codable, Sendable, Equatable {
    case tlsVerificationFailed(host: String, detail: String)
    case providerUnavailable(provider: String, reason: String)
    case commandFailed(executable: String, exitCode: Int32, stderr: String)
    case unauthorizedMutation(action: String)
    case snapshotCorrupted(path: String)
    case invalidStateTransition(from: String, to: String)
    case quotaPolicyUnverified(scope: String)
}
