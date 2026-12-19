import Foundation
import NetGuardCore
import XCTest
@testable import TrafficEngine

final class TrafficEngineTests: XCTestCase {

    private func makeUTCCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    func testInterfaceClassifierDeduplicatesVPNAndVirtualInterfaces() {
        XCTAssertEqual(InterfaceClassifier.classify("en0"), .physical)
        XCTAssertEqual(InterfaceClassifier.classify("en5"), .physical)
        XCTAssertTrue(InterfaceClassifier.classify("en0").isCountedInPhysicalTotal)

        XCTAssertEqual(InterfaceClassifier.classify("utun3"), .vpnTunnel)
        XCTAssertFalse(InterfaceClassifier.classify("utun3").isCountedInPhysicalTotal)

        XCTAssertEqual(InterfaceClassifier.classify("lo0"), .loopback)
        XCTAssertFalse(InterfaceClassifier.classify("lo0").isCountedInPhysicalTotal)

        XCTAssertEqual(InterfaceClassifier.classify("awdl0"), .virtualSystem)
        XCTAssertEqual(InterfaceClassifier.classify("bridge0"), .virtualSystem)
        XCTAssertFalse(InterfaceClassifier.classify("awdl0").isCountedInPhysicalTotal)
    }

    func testMultiInterfaceIndependentAccountingAndVPNDeduplication() {
        let tracker = InterfaceCounterTracker(calendar: makeUTCCalendar())
        let t0 = Date(timeIntervalSince1970: 1_796_716_800) // 2026-12-08 08:00:00 UTC

        // Cold start baselines (should produce 0 daily bytes, no fake uptime spike)
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 5_000_000, rawTxBytes: 1_000_000, capturedAt: t0, monotonicSeconds: 100.0),
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 2_000_000, rawTxBytes: 500_000, capturedAt: t0, monotonicSeconds: 100.0),
            RawInterfaceSample(interfaceName: "utun3", rawRxBytes: 9_000_000, rawTxBytes: 9_000_000, capturedAt: t0, monotonicSeconds: 100.0)
        ])
        XCTAssertEqual(tracker.physicalTotals().totalBytes, 0)

        // +2 seconds: en5 downloads 1 MiB, en0 uploads 512 KiB, utun3 also sees 1 MiB (VPN mirror)
        let t1 = t0.addingTimeInterval(2.0)
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 5_000_000 + 1_048_576, rawTxBytes: 1_000_000, capturedAt: t1, monotonicSeconds: 102.0),
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 2_000_000, rawTxBytes: 500_000 + 524_288, capturedAt: t1, monotonicSeconds: 102.0),
            RawInterfaceSample(interfaceName: "utun3", rawRxBytes: 9_000_000 + 1_048_576, rawTxBytes: 9_000_000, capturedAt: t1, monotonicSeconds: 102.0)
        ])

        let summaries = tracker.summaries()
        XCTAssertEqual(summaries["en5"]?.rxBytes, 1_048_576)
        XCTAssertEqual(summaries["en5"]?.txBytes, 0)
        XCTAssertEqual(summaries["en5"]?.rxBytesPerSec ?? 0, 524_288.0, accuracy: 0.1)
        XCTAssertEqual(summaries["en0"]?.txBytes, 524_288)
        XCTAssertEqual(summaries["utun3"]?.rxBytes, 1_048_576)

        // Physical totals must exclude utun3 so VPN traffic is never double-counted
        let physical = tracker.physicalTotals()
        XCTAssertEqual(physical.rxBytes, 1_048_576)
        XCTAssertEqual(physical.txBytes, 524_288)
        XCTAssertEqual(physical.totalBytes, 1_572_864)
    }

    func test32BitCounterWraparoundVsCounterReset() {
        let tracker = InterfaceCounterTracker(calendar: makeUTCCalendar())
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)

        // Near UInt32.max (4,294,967,295): 1000 bytes below wrap
        let nearMax = UInt64(UInt32.max) - 999
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: nearMax, rawTxBytes: 50_000_000, capturedAt: t0, monotonicSeconds: 10.0, is32BitCounter: true)
        ])

        // 1 second later: rx wraps to 2000 (delta = 1000 + 2000 = 3000 bytes); tx drops to 100 (plausible reset, NOT wrap)
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 2000, rawTxBytes: 100, capturedAt: t0.addingTimeInterval(1.0), monotonicSeconds: 11.0, is32BitCounter: true)
        ])

        let en5 = tracker.summaries()["en5"]!
        XCTAssertEqual(en5.rxBytes, 3000)
        XCTAssertEqual(en5.txBytes, 0) // Reset does not fabricate a 4 GiB spike!
        XCTAssertEqual(en5.counterWrapCount, 1)
        XCTAssertEqual(en5.counterResetCount, 1)
        XCTAssertEqual(en5.freshness, .stale)
    }

    func testSamplingGapFlagsStaleAndCrossDayRolloverArchives() {
        let cal = makeUTCCalendar()
        let tracker = InterfaceCounterTracker(calendar: cal, gapThresholdSeconds: 30.0)

        // 2026-12-08 23:59:50 UTC
        let day1Start = Date(timeIntervalSince1970: 1_796_774_390)
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 1000, rawTxBytes: 500, capturedAt: day1Start, monotonicSeconds: 500.0)
        ])

        // +5s still day 1: +2000 rx, +1000 tx
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 3000, rawTxBytes: 1500, capturedAt: day1Start.addingTimeInterval(5.0), monotonicSeconds: 505.0)
        ])
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytes, 2000)

        // +65s (sleep gap > 30s) crosses midnight into 2026-12-09 00:01:00 UTC
        let day2 = day1Start.addingTimeInterval(70.0)
        let archive = tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 3500, rawTxBytes: 1600, capturedAt: day2, monotonicSeconds: 570.0)
        ])

        XCTAssertNotNil(archive)
        XCTAssertEqual(archive?.dateKey, "2026-12-08")
        XCTAssertEqual(archive?.physicalRxBytes, 2000)
        XCTAssertEqual(archive?.physicalTxBytes, 1000)

        // Day 2 only contains the post-rollover delta (500 rx, 100 tx) and records the sleep gap
        let en5Day2 = tracker.summaries()["en5"]!
        XCTAssertEqual(en5Day2.rxBytes, 500)
        XCTAssertEqual(en5Day2.txBytes, 100)
        XCTAssertEqual(en5Day2.samplingGapCount, 1)
        XCTAssertEqual(en5Day2.freshness, .stale)
    }

    func testQuotaReconcilerHandlesSeparateBudgetsAndUnknownProvider() {
        let profile = QuotaProfile.nchuDormWiredBaseline // 7 GiB DL / 4 GiB UL / 11 GiB total (binary 1024-based)
        let gb: UInt64 = QuotaProfile.bytesPerBinaryGiB

        // Local DL = 6.0 GB (~85.7% -> strongWarning85), UL = 3.9 GB (97.5% -> critical95)
        // Provider is unknown (e.g., TLS failure) -> must not overwrite local or claim safe
        let status = QuotaReconciler.reconcile(
            profile: profile,
            localRxBytes: 6 * gb,
            localTxBytes: UInt64(3.9 * Double(gb)),
            localFreshness: .fresh,
            provider: ProviderUsageObservation(rxBytes: 0, txBytes: 0, observedAt: nil, freshness: .unknown)
        )

        XCTAssertEqual(status.download.alertLevel, .strongWarning85)
        XCTAssertEqual(status.upload.alertLevel, .critical95)
        XCTAssertEqual(status.overallAlertLevel, .critical95)
        XCTAssertEqual(status.providerFreshness, .unknown)
        XCTAssertNil(status.download.providerUsedBytes)

        // When both local and provider are unknown -> alertLevel must be .unknown, never .normal
        let unknownStatus = QuotaReconciler.reconcile(
            profile: profile,
            localRxBytes: 0,
            localTxBytes: 0,
            localFreshness: .unknown,
            provider: nil
        )
        XCTAssertEqual(unknownStatus.overallAlertLevel, .unknown)
        XCTAssertEqual(unknownStatus.download.alertLevel, .unknown)

        // R4 & M2: Stale local under 70% with no fresh provider flags isLowerBoundEstimate == true
        // AND must never claim green `.normal` (degrades to `.unknown`); fresh provider clears it.
        let staleLocal = QuotaReconciler.reconcile(
            profile: profile,
            localRxBytes: 2 * gb,
            localTxBytes: 1 * gb,
            localFreshness: .stale,
            provider: nil
        )
        XCTAssertTrue(staleLocal.download.isLowerBoundEstimate)
        XCTAssertTrue(staleLocal.upload.isLowerBoundEstimate)
        XCTAssertEqual(staleLocal.download.alertLevel, .unknown)
        XCTAssertEqual(staleLocal.overallAlertLevel, .unknown)

        let staleLocalFreshProvider = QuotaReconciler.reconcile(
            profile: profile,
            localRxBytes: 2 * gb,
            localTxBytes: 1 * gb,
            localFreshness: .stale,
            provider: ProviderUsageObservation(rxBytes: 3 * gb, txBytes: 2 * gb, observedAt: Date(), freshness: .fresh),
            providerComparisonVerified: true
        )
        XCTAssertFalse(staleLocalFreshProvider.download.isLowerBoundEstimate)
        XCTAssertFalse(staleLocalFreshProvider.upload.isLowerBoundEstimate)
        XCTAssertEqual(staleLocalFreshProvider.download.alertLevel, .normal)
    }

    func testSystemInterfaceReaderSmokeOnMacOS() {
        let samples = SystemInterfaceReader.readAll()
        XCTAssertFalse(samples.isEmpty, "macOS sysctl NET_RT_IFLIST2 should return at least lo0/en0")
        XCTAssertTrue(samples.allSatisfy { !$0.is32BitCounter })
    }

    func testResetAllClearsDailyTotalsAndReestablishesZeroDeltaBaseline() {
        let tracker = InterfaceCounterTracker(calendar: makeUTCCalendar())
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 1_000_000, rawTxBytes: 500_000, capturedAt: t0, monotonicSeconds: 10.0)
        ])
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 6_000_000, rawTxBytes: 1_500_000, capturedAt: t0.addingTimeInterval(2), monotonicSeconds: 12.0)
        ])
        XCTAssertEqual(tracker.physicalTotals().rxBytes, 5_000_000)

        // Simulate user "Delete All Local Data": resetAll() must wipe state so next tick starts at 0 delta
        tracker.resetAll()
        XCTAssertEqual(tracker.physicalTotals().totalBytes, 0)
        XCTAssertTrue(tracker.summaries().isEmpty)

        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 6_000_000, rawTxBytes: 1_500_000, capturedAt: t0.addingTimeInterval(4), monotonicSeconds: 14.0)
        ])
        XCTAssertEqual(tracker.physicalTotals().totalBytes, 0, "Deleted traffic must never resurrect on next tick")
    }

    func testUnpluggedInterfaceZerosRateAndStalePersistsForRestOfDay() {
        let tracker = InterfaceCounterTracker(calendar: makeUTCCalendar(), gapThresholdSeconds: 30.0)
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)

        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 1_000_000, rawTxBytes: 0, capturedAt: t0, monotonicSeconds: 10.0),
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 500_000, rawTxBytes: 0, capturedAt: t0, monotonicSeconds: 10.0)
        ])
        // +2s: en5 downloading at 500 KB/s
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 2_000_000, rawTxBytes: 0, capturedAt: t0.addingTimeInterval(2), monotonicSeconds: 12.0),
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 500_000, rawTxBytes: 0, capturedAt: t0.addingTimeInterval(2), monotonicSeconds: 12.0)
        ])
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytesPerSec ?? 0, 500_000.0, accuracy: 0.1)

        // Unplug en5: absent from next sample -> live rate MUST drop to 0 while dailyRx stays preserved
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 600_000, rawTxBytes: 0, capturedAt: t0.addingTimeInterval(4), monotonicSeconds: 14.0)
        ])
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytesPerSec, 0)
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytes, 1_000_000)

        // Sleep gap (> 30s) on en0 marks it `.stale`; subsequent normal 2s tick MUST KEEP it `.stale` for the rest of today!
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 700_000, rawTxBytes: 0, capturedAt: t0.addingTimeInterval(120), monotonicSeconds: 130.0)
        ])
        XCTAssertEqual(tracker.summaries()["en0"]?.freshness, .stale)

        tracker.ingest([
            RawInterfaceSample(interfaceName: "en0", rawRxBytes: 750_000, rawTxBytes: 0, capturedAt: t0.addingTimeInterval(122), monotonicSeconds: 132.0)
        ])
        XCTAssertEqual(tracker.summaries()["en0"]?.freshness, .stale, "Stale flag must persist for the rest of the calendar day after a sampling gap")
    }

    func testProviderNotListedNeverTurnsUnknownOrStaleLocalIntoNormal() {
        let now = Date(timeIntervalSince1970: 1_796_716_800)
        let gb = QuotaProfile.bytesPerBinaryGiB
        let notListed = ProviderUsageObservation(
            rxBytes: 0,
            txBytes: 0,
            observedAt: now,
            freshness: .fresh,
            listingState: .notListed
        )

        // 1. Unknown local + notListed provider MUST stay `.unknown` (never fabricate 0 GB / green normal)
        let unknownLocal = QuotaReconciler.reconcile(
            profile: .nchuDormWiredBaseline,
            localRxBytes: 0,
            localTxBytes: 0,
            localFreshness: .unknown,
            provider: notListed
        )
        XCTAssertEqual(unknownLocal.overallAlertLevel, .unknown)
        XCTAssertEqual(unknownLocal.providerListingState, .notListed)
        XCTAssertNil(unknownLocal.download.usageRatio)
        XCTAssertNil(unknownLocal.download.providerUsedBytes)

        // 2. Stale local (0 bytes after gap) + notListed provider MUST stay `.unknown` + lower bound
        let staleLocal = QuotaReconciler.reconcile(
            profile: .nchuDormWiredBaseline,
            localRxBytes: 0,
            localTxBytes: 0,
            localFreshness: .stale,
            provider: notListed
        )
        XCTAssertEqual(staleLocal.overallAlertLevel, .unknown)
        XCTAssertTrue(staleLocal.download.isLowerBoundEstimate)
        XCTAssertNil(staleLocal.download.providerUsedBytes)

        // 3. Fresh local + notListed provider uses local bytes cleanly without claiming provider = 0 GB exact
        let freshLocal = QuotaReconciler.reconcile(
            profile: .nchuDormWiredBaseline,
            localRxBytes: 3 * gb,
            localTxBytes: 1 * gb,
            localFreshness: .fresh,
            provider: notListed
        )
        XCTAssertEqual(freshLocal.overallAlertLevel, .normal)
        XCTAssertEqual(freshLocal.download.localUsedBytes, 3 * gb)
        XCTAssertNil(freshLocal.download.providerUsedBytes)
        XCTAssertEqual(freshLocal.providerListingState, .notListed)
    }

    func testEmptySamplePreservesDailyTotalsZerosRateAndFlagsStaleAndUnavailable() {
        let tracker = InterfaceCounterTracker(calendar: makeUTCCalendar())
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)

        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 1_000_000, rawTxBytes: 500_000, capturedAt: t0, monotonicSeconds: 10.0)
        ])
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 3_000_000, rawTxBytes: 1_000_000, capturedAt: t0.addingTimeInterval(2), monotonicSeconds: 12.0)
        ])
        XCTAssertFalse(tracker.lastSampleReadFailed)
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytesPerSec ?? 0, 1_000_000.0, accuracy: 0.1)

        // Empty sysctl read must preserve accumulated totals, clear stuck speed, and mark stale + read failed
        tracker.ingest([])
        XCTAssertTrue(tracker.lastSampleReadFailed)
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytes, 2_000_000)
        XCTAssertEqual(tracker.summaries()["en5"]?.txBytes, 500_000)
        XCTAssertEqual(tracker.summaries()["en5"]?.rxBytesPerSec, 0)
        XCTAssertEqual(tracker.summaries()["en5"]?.txBytesPerSec, 0)
        XCTAssertEqual(tracker.summaries()["en5"]?.freshness, .stale)

        // Next valid sample clears lastSampleReadFailed
        tracker.ingest([
            RawInterfaceSample(interfaceName: "en5", rawRxBytes: 3_200_000, rawTxBytes: 1_100_000, capturedAt: t0.addingTimeInterval(4), monotonicSeconds: 14.0)
        ])
        XCTAssertFalse(tracker.lastSampleReadFailed)
    }
}
