import XCTest
@testable import NetGuardCore

final class PluginCapabilityTests: XCTestCase {
    func testManifestValidationAndFailClosedPermissionGate() throws {
        XCTAssertThrowsError(try PluginManifest(schemaVersion: 2, id: "p1", version: "1.0", capabilities: [.readTrafficSummary]))
        XCTAssertThrowsError(try PluginManifest(id: "Invalid ID", version: "1.0", capabilities: [.readTrafficSummary]))
        XCTAssertThrowsError(try PluginManifest(id: "p1", version: "bad version", capabilities: [.readTrafficSummary]))
        XCTAssertThrowsError(try PluginManifest(id: "p1", version: "1.0", optInRequired: false, capabilities: [.readTrafficSummary]))

        let manifest = try PluginManifest(id: "obs.widget", version: "1.0.0", capabilities: [.readTrafficSummary, .readDiagnostics])
        var gate = PluginPermissionGate()
        XCTAssertThrowsError(try gate.authorize(.readTrafficSummary, for: manifest))

        // Granting an undeclared capability must not expand manifest scope.
        gate.setGrants([.readTrafficSummary, .provideQuotaPolicy], for: manifest)
        XCTAssertNoThrow(try gate.authorize(.readTrafficSummary, for: manifest))
        XCTAssertThrowsError(try gate.authorize(.provideQuotaPolicy, for: manifest))
        XCTAssertThrowsError(try gate.authorize(.readDiagnostics, for: manifest))

        gate.revokeAll(for: manifest.id)
        XCTAssertThrowsError(try gate.authorize(.readTrafficSummary, for: manifest))
    }
}
