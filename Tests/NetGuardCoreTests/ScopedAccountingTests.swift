import XCTest
@testable import NetGuardCore

final class ScopedAccountingTests: XCTestCase {
    func s(_ id: String, _ n: UInt64, _ scope: NetworkScope, _ identity: String = "a") -> ScopedInterfaceSample {
        ScopedInterfaceSample(counters: InterfaceCounters(interfaceID: id, received: n, sent: n),
                              scope: scope, identity: identity)
    }
    func testIndependentScopesAndChangedIdentity() {
        var engine = ScopedCounterAccumulator()
        _ = engine.ingest([s("en0", 100, .campusWifi), s("en6", 200, .dorm)], day: "d", uptime: 1)
        let d = engine.ingest([s("en0", 110, .campusWifi), s("en6", 230, .dorm)], day: "d", uptime: 2)
        XCTAssertEqual(d["en0"]?.delta.received, 10)
        XCTAssertEqual(d["en6"]?.scope, .dorm)
        XCTAssertEqual(d["en6"]?.delta.received, 30)
        let changed = engine.ingest([s("en0", 120, .campusWifi, "b")], day: "d", uptime: 3)
        XCTAssertEqual(changed["en0"]?.scope, .unknown)
        XCTAssertEqual(changed["en0"]?.delta.received, 10)
    }
    func testGapAndMidnight() {
        var engine = ScopedCounterAccumulator()
        _ = engine.ingest([s("en0", 10, .external)], day: "d", uptime: 1)
        XCTAssertEqual(engine.ingest([s("en0", 30, .external)], day: "d", uptime: 8)["en0"]?.delta.quality, .unknown)
        XCTAssertEqual(engine.ingest([s("en0", 40, .external)], day: "e", uptime: 9)["en0"]?.delta.quality, .unknown)
    }
    func testQuotaUsesSeparateLimitsAndUnknown() {
        let p = QuotaProfile(providerID: "test", scope: .dorm, receiveLimit: 700, sendLimit: 400,
                             totalLimit: 1100, resetTimeZoneID: "Asia/Taipei", policySource: "fixture", policyVerified: true)
        XCTAssertEqual(QuotaEvaluator.assess(profile: p, received: 0, sent: 380, quality: .measured), .critical)
        XCTAssertEqual(QuotaEvaluator.assess(profile: p, received: 490, sent: 0, quality: .measured), .warning)
        XCTAssertEqual(QuotaEvaluator.assess(profile: p, received: 0, sent: 0, quality: .unknown), .unknown)
    }

    func testMissingInterfaceReportsUnknownWithoutDiscardingOtherDeltas() {
        var engine = ScopedCounterAccumulator()
        _ = engine.ingest([s("en0", 10, .dorm), s("en1", 20, .external)], day: "d", uptime: 1)
        let next = engine.ingest([s("en0", 15, .dorm)], day: "d", uptime: 2)
        XCTAssertEqual(next["en0"]?.delta.received, 5)
        XCTAssertEqual(next["en1"]?.delta.quality, .unknown)
        let again = engine.ingest([s("en0", 20, .dorm)], day: "d", uptime: 3)
        XCTAssertNil(again["en1"])
    }

    func testInvalidClockDoesNotSeedBaseline() {
        var engine = ScopedCounterAccumulator()
        _ = engine.ingest([s("en0", 10, .dorm)], day: "d", uptime: 1)
        XCTAssertEqual(engine.ingest([s("en0", 20, .dorm)], day: "d", uptime: .nan)["en0"]?.delta.quality, .unknown)
        XCTAssertEqual(engine.ingest([s("en0", 30, .dorm)], day: "d", uptime: 2)["en0"]?.delta.quality, .unknown)
        XCTAssertEqual(engine.ingest([s("en0", 35, .dorm)], day: "d", uptime: 3)["en0"]?.delta.received, 5)
    }

    func testNonQuotaUsageDoesNotConfuseUnknownWithExternal() {
        var ledger = DailyTrafficLedger()
        XCTAssertTrue(ledger.add(scope: .dorm, received: 100, sent: 20))
        XCTAssertTrue(ledger.add(scope: .external, received: 30, sent: 4))
        XCTAssertTrue(ledger.add(scope: .unknown, received: 40, sent: 7))
        let unknown = NonQuotaUsageDisplay.select(scope: .unknown, ledger: ledger,
            todayObserved: true, externalObserved: true)
        XCTAssertEqual(unknown?.kind, .allObserved)
        XCTAssertEqual(unknown?.totals, DailyScopeTotals(received: 170, sent: 31))
        let external = NonQuotaUsageDisplay.select(scope: .external, ledger: ledger,
            todayObserved: true, externalObserved: true)
        XCTAssertEqual(external?.kind, .external)
        XCTAssertEqual(external?.totals, DailyScopeTotals(received: 30, sent: 4))
        XCTAssertEqual(NonQuotaUsageDisplay.select(scope: .external, ledger: ledger,
            todayObserved: true, externalObserved: false)?.kind, .allObserved)
        for scope in [NetworkScope.dorm, .campusWifi] {
            XCTAssertNil(NonQuotaUsageDisplay.select(scope: scope, ledger: ledger,
                todayObserved: true, externalObserved: true))
        }
        for scope in [NetworkScope.unknown, .external] {
            XCTAssertNil(NonQuotaUsageDisplay.select(scope: scope, ledger: ledger,
                todayObserved: false, externalObserved: true))
        }
    }

    func testNonQuotaUsageDistinguishesMeasuredZeroFromMissing() {
        let ledger = DailyTrafficLedger()
        XCTAssertNil(NonQuotaUsageDisplay.select(scope: .unknown, ledger: ledger,
            todayObserved: false, externalObserved: false))
        let zero = NonQuotaUsageDisplay.select(scope: .unknown, ledger: ledger,
            todayObserved: true, externalObserved: false)
        XCTAssertEqual(zero?.kind, .allObserved)
        XCTAssertEqual(zero?.totals, DailyScopeTotals())
        let externalZero = NonQuotaUsageDisplay.select(scope: .external, ledger: ledger,
            todayObserved: true, externalObserved: true)
        XCTAssertEqual(externalZero?.kind, .external)
        XCTAssertEqual(externalZero?.totals, DailyScopeTotals())
    }

    func testSavedNetworkProfilesRequireExactEvidenceAndValidateRestore() throws {
        let id = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        let profile = try XCTUnwrap(SavedNetworkProfile(id: id, ssid: "Guest", alias: "Library", category: .external))
        XCTAssertEqual(SavedNetworkProfile.matching([profile], id: id, ssid: "Guest"), profile)
        XCTAssertNil(SavedNetworkProfile.matching([profile], id: other, ssid: "Guest"))
        XCTAssertNil(SavedNetworkProfile.matching([profile], id: id, ssid: "Other"))
        XCTAssertNil(SavedNetworkProfile.matching([profile], id: nil, ssid: "Guest"))
        XCTAssertNil(SavedNetworkProfile.matching([profile, profile], id: id, ssid: "Guest"))
        XCTAssertEqual(SavedNetworkProfile.restore(try JSONEncoder().encode([profile])), [profile])
        XCTAssertNil(SavedNetworkProfile.restore(try JSONEncoder().encode([profile, profile])))
        XCTAssertNil(SavedNetworkProfile(id: "invalid", ssid: "Guest", alias: "Library", category: .external))
        XCTAssertNil(SavedNetworkProfile(id: id, ssid: "Guest", alias: "\n", category: .external))
        XCTAssertNil(SavedNetworkProfile(id: id, ssid: "Guest", alias: String(repeating: "x", count: 129), category: .external))
    }

    func testDuplicateScopeProjectionNeverTraps() {
        XCTAssertEqual(InterfaceScopeProjection.scopes([s("en0", 10, .dorm), s("en0", 20, .external), s("en1", 30, .campusWifi)]),
                       ["en0": .unknown, "en1": .campusWifi])
    }

}
