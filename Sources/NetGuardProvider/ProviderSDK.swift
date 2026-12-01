import Foundation

public enum ProviderSDKError: Error, Equatable, Sendable {
    case invalidID
    case duplicateProvider
    case invalidMetadata
}

/// Versioned metadata describing an external or local quota policy provider.
/// Policy verification must be asserted explicitly; never inferred from presence.
public struct QuotaProviderDescriptor: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let policyVerified: Bool
    public let resetTimeZoneID: String
    public let supportsLiveReconciliation: Bool

    public init(id: String, displayName: String, policyVerified: Bool,
                resetTimeZoneID: String, supportsLiveReconciliation: Bool) throws {
        guard (1...64).contains(id.count),
              id.unicodeScalars.allSatisfy({
                  ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) ||
                  $0 == "." || $0 == "-" || $0 == "_"
              }) else {
            throw ProviderSDKError.invalidID
        }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(trimmed.count),
              TimeZone(identifier: resetTimeZoneID) != nil else {
            throw ProviderSDKError.invalidMetadata
        }
        self.id = id
        self.displayName = trimmed
        self.policyVerified = policyVerified
        self.resetTimeZoneID = resetTimeZoneID
        self.supportsLiveReconciliation = supportsLiveReconciliation
    }
}

/// Extensible read-only quota provider contract for R6 multi-provider support.
public protocol QuotaProvider: Sendable {
    var descriptor: QuotaProviderDescriptor { get }
    func observe(payload: Data, identity: String, day: String, retrievedAt: Date) -> ProviderObservation
}

/// Bounded in-memory provider registry with deterministic lookup and fail-closed registration.
public struct ProviderRegistry: Sendable {
    private var providers: [String: any QuotaProvider] = [:]

    public init() {}

    public mutating func register(_ provider: any QuotaProvider) throws {
        let id = provider.descriptor.id
        guard providers[id] == nil else { throw ProviderSDKError.duplicateProvider }
        providers[id] = provider
    }

    public func provider(id: String) -> (any QuotaProvider)? {
        providers[id]
    }

    public var descriptors: [QuotaProviderDescriptor] {
        providers.values.map(\.descriptor).sorted { $0.id < $1.id }
    }
}

/// Reference offline/fixture provider for non-campus or custom-policy environments.
public struct StaticUnavailableProvider: QuotaProvider {
    public let descriptor: QuotaProviderDescriptor

    public init(descriptor: QuotaProviderDescriptor) {
        self.descriptor = descriptor
    }

    public func observe(payload: Data, identity: String, day: String, retrievedAt: Date) -> ProviderObservation {
        let stamp = ISO8601DateFormatter().string(from: retrievedAt)
        return ProviderObservation(status: .unavailable, requestedDate: day, retrievedAt: stamp,
                                   rank: nil, downloadDisplay: nil, uploadDisplay: nil,
                                   totalDisplay: nil, unitsVerified: nil,
                                   errorCode: payload.isEmpty ? .unexpectedResponse : .unrecognizedRanking)
    }
}
