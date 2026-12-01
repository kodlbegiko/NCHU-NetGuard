import XCTest
@testable import NetGuardProvider

final class ProviderSDKTests: XCTestCase {
    func testDescriptorValidationAndRegistryDeterminism() throws {
        XCTAssertThrowsError(try QuotaProviderDescriptor(id: "Bad ID!", displayName: "X", policyVerified: false, resetTimeZoneID: "Asia/Taipei", supportsLiveReconciliation: false))
        XCTAssertThrowsError(try QuotaProviderDescriptor(id: "ok.id", displayName: "   ", policyVerified: false, resetTimeZoneID: "Asia/Taipei", supportsLiveReconciliation: false))
        XCTAssertThrowsError(try QuotaProviderDescriptor(id: "ok.id", displayName: "Valid", policyVerified: false, resetTimeZoneID: "Invalid/Zone", supportsLiveReconciliation: false))

        let d1 = try QuotaProviderDescriptor(id: "nchu.dorm", displayName: "NCHU Dorm", policyVerified: false, resetTimeZoneID: "Asia/Taipei", supportsLiveReconciliation: false)
        let d2 = try QuotaProviderDescriptor(id: "home.custom", displayName: "Home Budget", policyVerified: true, resetTimeZoneID: "UTC", supportsLiveReconciliation: true)
        let p1 = StaticUnavailableProvider(descriptor: d1)
        let p2 = StaticUnavailableProvider(descriptor: d2)

        var registry = ProviderRegistry()
        try registry.register(p1)
        try registry.register(p2)
        XCTAssertThrowsError(try registry.register(p1))
        XCTAssertEqual(registry.descriptors.map(\.id), ["home.custom", "nchu.dorm"])
        XCTAssertEqual(registry.provider(id: "nchu.dorm")?.descriptor, d1)
        XCTAssertNil(registry.provider(id: "missing"))

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let emptyObs = p1.observe(payload: Data(), identity: "id-1", day: "2026-12-02", retrievedAt: now)
        XCTAssertEqual(emptyObs.status, .unavailable)
        XCTAssertEqual(emptyObs.errorCode, .unexpectedResponse)

        let bodyObs = p1.observe(payload: Data("html".utf8), identity: "id-1", day: "2026-12-02", retrievedAt: now)
        XCTAssertEqual(bodyObs.errorCode, .unrecognizedRanking)
    }
}
