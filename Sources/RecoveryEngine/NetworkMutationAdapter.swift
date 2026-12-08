import Foundation
import NetGuardCore

/// Allowlisted platform operations for network state observation and authorized mutations.
/// Implementations in production wrap `networksetup`/SystemConfiguration; CI uses in-memory mocks.
public protocol NetworkMutationAdapter: Sendable {
    func currentServiceOrder() async throws -> [String]
    func currentDisabledServices() async throws -> [String]
    func currentAdditionalRoutes(service: String) async throws -> [String]
    func reorderServices(_ orderedServices: [String]) async throws
    func setAdditionalRoutes(service: String, routes: [String]) async throws
    func clearAdditionalRoutes(service: String) async throws
    func enableService(_ service: String) async throws
    func disableService(_ service: String) async throws
}

public extension NetworkMutationAdapter {
    func currentDisabledServices() async throws -> [String] { [] }
    func disableService(_ service: String) async throws {}
}
