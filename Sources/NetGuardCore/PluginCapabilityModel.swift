import Foundation

public enum PluginCapability: String, Codable, CaseIterable, Hashable, Sendable {
    case readTrafficSummary
    case readHistorySummary
    case readDiagnostics
    case provideQuotaPolicy
}

public enum PluginCapabilityError: Error, Equatable, Sendable {
    case unsupportedSchema
    case invalidID
    case invalidVersion
    case optInRequired
    case capabilityDenied(PluginCapability)
}

/// Schema-versioned, least-privilege plugin manifest.
/// Plugins never receive network-mutation, process-control, or raw PII capabilities.
public struct PluginManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let id: String
    public let version: String
    public let optInRequired: Bool
    public let capabilities: Set<PluginCapability>

    public init(schemaVersion: Int = 1, id: String, version: String,
                optInRequired: Bool = true, capabilities: Set<PluginCapability>) throws {
        guard schemaVersion == 1 else { throw PluginCapabilityError.unsupportedSchema }
        guard (1...64).contains(id.count),
              id.unicodeScalars.allSatisfy({
                  ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) ||
                  $0 == "." || $0 == "-" || $0 == "_"
              }) else {
            throw PluginCapabilityError.invalidID
        }
        guard (1...32).contains(version.count),
              version.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw PluginCapabilityError.invalidVersion
        }
        guard optInRequired else { throw PluginCapabilityError.optInRequired }
        self.schemaVersion = schemaVersion
        self.id = id
        self.version = version
        self.optInRequired = optInRequired
        self.capabilities = capabilities
    }
}

/// Fail-closed capability gate enforcing explicit user grants per plugin.
public struct PluginPermissionGate: Sendable {
    private var grants: [String: Set<PluginCapability>] = [:]

    public init() {}

    public mutating func setGrants(_ capabilities: Set<PluginCapability>, for manifest: PluginManifest) {
        grants[manifest.id] = capabilities.intersection(manifest.capabilities)
    }

    public mutating func revokeAll(for pluginID: String) {
        grants.removeValue(forKey: pluginID)
    }

    public func authorize(_ capability: PluginCapability, for manifest: PluginManifest) throws {
        guard manifest.capabilities.contains(capability),
              let granted = grants[manifest.id],
              granted.contains(capability) else {
            throw PluginCapabilityError.capabilityDenied(capability)
        }
    }
}
