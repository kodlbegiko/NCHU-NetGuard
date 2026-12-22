import DataStore
import Foundation
import NetGuardCore
import TrafficEngine
import XCTest

final class QuotaNotificationPersistenceTests: XCTestCase {
    func testTheHighestEnqueuedLevelPersistsAcrossOpeningAndCannotBeLowered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("history.sqlite").path
        let current = try SQLiteTrafficStore(path: path)
        let profile = QuotaProfile.nchuDormWiredBaseline
        let day = "2026-12-17"
        let high = try XCTUnwrap(QuotaNotificationPlanner.candidates(dayKey: day, profile: profile, used: .init(rx: .max), freshness: .fresh).first)
        let low = try XCTUnwrap(QuotaNotificationPlanner.candidates(dayKey: day, profile: profile, used: .init(rx: UInt64(4.95 * Double(QuotaProfile.bytesPerBinaryGiB))), freshness: .fresh).first)
        try await current.recordQuotaNotificationAccepted(high)
        try await current.recordQuotaNotificationAccepted(low)
        let next = try SQLiteTrafficStore(path: path)
        let level = try await next.acceptedQuotaNotificationLevel(for: low)
        XCTAssertEqual(level, 95)
        XCTAssertFalse(low.isNew(after: level))
        try await next.pruneOlderThan(cutoffDateKey: "2026-12-18")
        let pruned = try await next.acceptedQuotaNotificationLevel(for: high)
        XCTAssertEqual(pruned, 0)
    }

    func testDeletingHistoryAlsoClearsNotificationWatermarks() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        let candidate = try XCTUnwrap(QuotaNotificationPlanner.candidates(
            dayKey: "2026-12-17", profile: .nchuCampusWifiBaseline, used: .init(rx: .max), freshness: .fresh
        ).first)
        try await store.recordQuotaNotificationAccepted(candidate)
        try await store.deleteAllData()
        let cleared = try await store.acceptedQuotaNotificationLevel(for: candidate)
        XCTAssertEqual(cleared, 0)
    }
}
