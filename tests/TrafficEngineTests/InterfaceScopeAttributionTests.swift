import Foundation
import NetGuardCore
@testable import TrafficEngine
import XCTest

final class InterfaceScopeAttributionTests: XCTestCase {
    private func nic(_ name: String, freshness: DataFreshness = .fresh, rate: Double = 0) -> InterfaceDailySummary {
        InterfaceDailySummary(
            interfaceName: name, kind: InterfaceClassifier.classify(name),
            rxBytes: 0, txBytes: 0, rxBytesPerSec: rate, txBytesPerSec: 0, freshness: freshness,
            samplingGapCount: 0, counterResetCount: 0, counterWrapCount: 0
        )
    }

    func testViewingAnotherLedgerCannotRelabelPhysicalTraffic() {
        var attribution = InterfaceScopeAttribution()
        let probe = attribution.beginProbe()
        XCTAssertTrue(attribution.publish(["en5": .dormWired, "en0": .campusWifi], for: probe))
        let summaries = [nic("en5", rate: 50), nic("en0", rate: 10)]
        let sample = Set(["en5", "en0"])
        XCTAssertTrue(attribution.stableInterfaces(in: sample).isEmpty)
        let stable = attribution.stableInterfaces(in: sample)

        var ledger = ScopedDailyLedger()
        ledger.startDay("2026-12-17")
        ledger.restore(dateKey: "2026-12-17", base: [:])
        let viewingSequence: [QuotaScope] = [.dormWired, .externalUnmetered, .campusWifi, .dormWired]
        for viewing in viewingSequence {
            _ = attribution.observe(viewing, summaries: summaries, sampledInterfaces: stable, hasRestoredHistory: true)
            ledger.record(scope: attribution.scope(for: "en5").rawValue, bytes: .init(rx: 50))
            ledger.record(scope: attribution.scope(for: "en0").rawValue, bytes: .init(rx: 10))
        }
        XCTAssertEqual(ledger.totals[QuotaScope.dormWired.rawValue]?.rx, 200)
        XCTAssertEqual(ledger.totals[QuotaScope.campusWifi.rawValue]?.rx, 40)
        XCTAssertNil(ledger.totals[QuotaScope.externalUnmetered.rawValue])
    }

    func testOnlySameScopePhysicalSamplesDetermineFreshnessAndRate() {
        var attribution = InterfaceScopeAttribution()
        let probe = attribution.beginProbe()
        XCTAssertTrue(attribution.publish(["en5": .dormWired, "en0": .campusWifi, "utun4": .dormWired], for: probe))
        let summaries = [nic("en5", rate: 300), nic("en0", freshness: .stale, rate: 50), nic("utun4", rate: 600)]
        let names = Set(summaries.map(\.interfaceName))
        _ = attribution.stableInterfaces(in: names)
        let stable = attribution.stableInterfaces(in: names)

        let wired = attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: stable, hasRestoredHistory: true)
        XCTAssertEqual(wired.freshness, .fresh)
        XCTAssertEqual(wired.rxBytesPerSecond, 300)
        XCTAssertEqual(attribution.observe(.campusWifi, summaries: summaries, sampledInterfaces: stable, hasRestoredHistory: true).freshness, .stale)

        let tunnelOnly = attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: ["utun4"], hasRestoredHistory: true)
        XCTAssertEqual(tunnelOnly.freshness, .unknown)
        XCTAssertEqual(tunnelOnly.rxBytesPerSecond, 0)
        XCTAssertEqual(attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: stable, hasRestoredHistory: false).freshness, .stale)
    }

    func testMissingSampleAndMeasuredZeroAreDifferent() {
        var attribution = InterfaceScopeAttribution()
        let probe = attribution.beginProbe()
        attribution.publish(["en5": .dormWired], for: probe)
        let summaries = [nic("en5")]
        let first = attribution.stableInterfaces(in: ["en5"])
        XCTAssertEqual(attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: first, hasRestoredHistory: true).freshness, .unknown)

        let second = attribution.stableInterfaces(in: ["en5"])
        let measured = attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: second, hasRestoredHistory: true)
        XCTAssertEqual(measured.freshness, .fresh)
        XCTAssertEqual(measured.rxBytesPerSecond, 0)

        let missing = attribution.stableInterfaces(in: [])
        XCTAssertEqual(attribution.observe(.dormWired, summaries: summaries, sampledInterfaces: missing, hasRestoredHistory: true).freshness, .unknown)
        XCTAssertTrue(attribution.stableInterfaces(in: ["en5"]).isEmpty, "First sample back cannot label the intervening delta")
    }

    func testNetworkChangeRejectsLateProbeAndQuarantinesFirstCounterInterval() {
        var attribution = InterfaceScopeAttribution()
        let old = attribution.beginProbe()
        attribution.publish(["en0": .campusWifi], for: old)
        _ = attribution.stableInterfaces(in: ["en0"])
        XCTAssertEqual(attribution.stableInterfaces(in: ["en0"]), ["en0"])

        attribution.invalidate()
        XCTAssertEqual(attribution.scope(for: "en0"), .unclassified)
        let fresh = attribution.beginProbe()
        XCTAssertFalse(attribution.publish(["en0": .campusWifi], for: old))
        XCTAssertTrue(attribution.publish(["en0": .externalUnmetered], for: fresh))
        XCTAssertTrue(attribution.stableInterfaces(in: ["en0"]).isEmpty)
        XCTAssertEqual(attribution.stableInterfaces(in: ["en0"]), ["en0"])
        XCTAssertEqual(attribution.scope(for: "en0"), .externalUnmetered)
    }

    func testChangedClassificationAlsoQuarantinesIntervalWithoutPathSignal() {
        var attribution = InterfaceScopeAttribution()
        let old = attribution.beginProbe()
        attribution.publish(["en0": .campusWifi], for: old)
        _ = attribution.stableInterfaces(in: ["en0"])
        let fresh = attribution.beginProbe()
        attribution.publish(["en0": .externalUnmetered], for: fresh)
        XCTAssertTrue(attribution.stableInterfaces(in: ["en0"]).isEmpty)
    }

    func testUnverifiedProviderRankingDoesNotConvertUnknownIntoGreen() {
        let ranking = ProviderUsageObservation(rxBytes: 10, txBytes: 10, observedAt: Date(timeIntervalSince1970: 1_800_000_000), freshness: .fresh)
        let result = QuotaReconciler.reconcile(
            profile: .nchuDormWiredBaseline,
            localRxBytes: 0, localTxBytes: 0, localFreshness: .unknown,
            provider: ranking
        )
        XCTAssertEqual(result.providerListingState, .exact, "The observations remain available to show")
        XCTAssertEqual(result.overallAlertLevel, .unknown)
        XCTAssertNil(result.download.providerUsedBytes)
        XCTAssertNil(result.download.conservativeRemainingBytes)
    }
}
