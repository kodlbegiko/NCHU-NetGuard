import Foundation

/// Semantic version for versioned NetGuardCore contracts.
public enum NetGuardSchema {
    public static let currentVersion = "1.0"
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
