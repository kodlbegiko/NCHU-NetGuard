import Foundation
import NetGuardCore

public struct NCHUBlockStatus: Codable, Sendable, Equatable {
    public let isBlocked: Bool
    public let reason: String?
    public let observedAt: Date
    public let freshness: DataFreshness

    public init(isBlocked: Bool, reason: String?, observedAt: Date, freshness: DataFreshness) {
        self.isBlocked = isBlocked
        self.reason = reason
        self.observedAt = observedAt
        self.freshness = freshness
    }

    /// Cache age is about retrieval, not proof that the provider's status has not changed.
    public func assessed(at now: Date, maxAgeSeconds: TimeInterval) -> Self {
        guard freshness == .fresh else { return self }
        let age = now.timeIntervalSince(observedAt)
        guard age.isFinite, maxAgeSeconds.isFinite, age >= 0, maxAgeSeconds >= 0 else {
            return Self(isBlocked: false, reason: nil, observedAt: observedAt, freshness: .unknown)
        }
        guard age <= maxAgeSeconds else {
            return Self(isBlocked: isBlocked, reason: reason, observedAt: observedAt, freshness: .stale)
        }
        return self
    }
}
