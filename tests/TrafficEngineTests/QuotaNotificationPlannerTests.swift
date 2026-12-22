import NetGuardCore
import TrafficEngine
import XCTest

final class QuotaNotificationPlannerTests: XCTestCase {
    private let day = "2026-12-17"

    func testJumpChoosesHighestPerDirectionOnly() {
        let gib = Double(QuotaProfile.bytesPerBinaryGiB)
        let p = QuotaNotificationPlanner.candidates(
            dayKey: day, profile: .nchuDormWiredBaseline, used: .init(rx: UInt64(6.72 * gib), tx: UInt64(2.85 * gib)), freshness: .fresh
        )
        XCTAssertEqual(p.map(\.direction), [.download, .upload])
        XCTAssertEqual(p.map(\.percent), [95, 70])
    }

    func testUnclassifiedAndStaleEvidenceNeverTrigger() {
        let p = QuotaProfile(id: "fixture", name: "Fixture", scope: .unclassified, downloadLimitBytes: 1, uploadLimitBytes: 1, totalLimitBytes: 1)
        XCTAssertTrue(QuotaNotificationPlanner.candidates(dayKey: day, profile: p, used: .init(rx: .max, tx: .max), freshness: .fresh).isEmpty)
        for freshness in [DataFreshness.unknown, .stale] {
            XCTAssertTrue(QuotaNotificationPlanner.candidates(dayKey: day, profile: .nchuCampusWifiBaseline, used: .init(rx: .max, tx: .max), freshness: freshness).isEmpty)
        }
    }

    func testIntegerBoundaryAndOverflowSafeComparison() {
        let p = QuotaProfile(id: "fixture", name: "Fixture", scope: .dormWired, downloadLimitBytes: 101, uploadLimitBytes: .max, totalLimitBytes: nil)
        XCTAssertTrue(QuotaNotificationPlanner.candidates(dayKey: day, profile: p, used: .init(rx: 70), freshness: .fresh).isEmpty)
        XCTAssertEqual(QuotaNotificationPlanner.candidates(dayKey: day, profile: p, used: .init(rx: 71, tx: .max), freshness: .fresh).map(\.percent), [70, 95])
    }

    func testSameLaneDeduplicatesLevelsAfterRestartAndSeparatesDays() throws {
        let p = QuotaProfile.nchuDormWiredBaseline
        let gib = Double(QuotaProfile.bytesPerBinaryGiB)
        let low = try XCTUnwrap(QuotaNotificationPlanner.candidates(dayKey: day, profile: p, used: .init(rx: UInt64(4.95 * gib)), freshness: .fresh).first)
        let high = try XCTUnwrap(QuotaNotificationPlanner.candidates(dayKey: day, profile: p, used: .init(rx: .max), freshness: .fresh).first)
        let next = try XCTUnwrap(QuotaNotificationPlanner.candidates(dayKey: "2026-12-18", profile: p, used: .init(rx: .max), freshness: .fresh).first)
        XCTAssertFalse(low.isNew(after: high.percent))
        XCTAssertTrue(high.isNew(after: low.percent))
        XCTAssertEqual(low.laneID, high.laneID)
        XCTAssertNotEqual(low.requestID, high.requestID)
        XCTAssertNotEqual(high.laneID, next.laneID)
        XCTAssertTrue(QuotaNotificationPlanner.candidates(dayKey: "2026-02-29", profile: p, used: .init(rx: .max), freshness: .fresh).isEmpty)
    }
}
