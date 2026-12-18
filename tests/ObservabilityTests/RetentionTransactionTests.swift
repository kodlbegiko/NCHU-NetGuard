import DataStore
import Foundation
import NetGuardCore
import SQLite3
import TrafficEngine
import XCTest

final class RetentionTransactionTests: XCTestCase, @unchecked Sendable {
    private let oldDate = "2026-12-16"
    private let cutoff = "2026-12-17"
    private let scope = "dormWired"

    func testDatedCleanupRollsBackWhenNotificationRemovalFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteTrafficStore(path: path)
        let oldNotice = try await seed(store, day: oldDate, bytes: 100)
        try executeFixtureSQL(at: path, """
            CREATE TRIGGER fixture_block_delete BEFORE DELETE ON quota_notification_watermark
            BEGIN SELECT RAISE(ABORT, 'fixture notification write failed'); END;
            """)

        do {
            try await store.pruneOlderThan(cutoffDateKey: cutoff)
            XCTFail("a failed delete must not succeed")
        } catch {
            let keptTraffic = try await store.fetchDaily(dateKey: oldDate, scope: scope)
            let keptNotice = try await store.acceptedQuotaNotificationLevel(for: oldNotice)
            XCTAssertEqual(keptTraffic?.rxBytes, 100)
            XCTAssertEqual(keptNotice, 95)
        }
    }

    func testManualRetentionRollsBackAllTablesAndAllowsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteTrafficStore(path: path)
        let oldNotice = try await seed(store, day: oldDate, bytes: 100)
        let retainedNotice = try await seed(store, day: cutoff, bytes: 200)
        for (index, id) in ["old", "retained"].enumerated() {
            try await store.appendAuditEvent(EventRecord(
                id: id, timestamp: Date(timeIntervalSince1970: TimeInterval(index + 1)),
                category: .traffic, reason: "fixture", outcome: .observed
            ))
        }
        try executeFixtureSQL(at: path, """
            CREATE TRIGGER fixture_block_delete BEFORE DELETE ON event_audit
            BEGIN SELECT RAISE(ABORT, 'fixture audit write failed'); END;
            """)

        do {
            try await store.applyRetentionPolicy(cutoffDateKey: cutoff, keepLatestAuditEvents: 1)
            XCTFail("a failed delete must not succeed")
        } catch {
            let traffic = try await store.fetchDaily(dateKey: oldDate, scope: scope)
            let notice = try await store.acceptedQuotaNotificationLevel(for: oldNotice)
            let audit = try await store.fetchRecentAuditEvents()
            XCTAssertEqual(traffic?.rxBytes, 100)
            XCTAssertEqual(notice, 95)
            XCTAssertEqual(audit.map(\.id), ["retained", "old"])
        }

        try executeFixtureSQL(at: path, "DROP TRIGGER fixture_block_delete;")
        try await store.applyRetentionPolicy(cutoffDateKey: cutoff, keepLatestAuditEvents: 1)
        let removedTraffic = try await store.fetchDaily(dateKey: oldDate, scope: scope)
        let keptTraffic = try await store.fetchDaily(dateKey: cutoff, scope: scope)
        let removedNotice = try await store.acceptedQuotaNotificationLevel(for: oldNotice)
        let keptNotice = try await store.acceptedQuotaNotificationLevel(for: retainedNotice)
        let keptAudit = try await store.fetchRecentAuditEvents()
        XCTAssertNil(removedTraffic)
        XCTAssertEqual(keptTraffic?.rxBytes, 200)
        XCTAssertEqual(removedNotice, 0)
        XCTAssertEqual(keptNotice, 95)
        XCTAssertEqual(keptAudit.map(\.id), ["retained"])
    }

    private func seed(_ store: SQLiteTrafficStore, day: String, bytes: UInt64) async throws -> QuotaNotificationCandidate {
        try await store.upsertDaily(DailyTrafficRow(dateKey: day, scope: scope, rxBytes: bytes, txBytes: 0))
        let notice = try XCTUnwrap(QuotaNotificationPlanner.candidates(
            dayKey: day, profile: .nchuDormWiredBaseline, used: .init(rx: UInt64.max), freshness: .fresh
        ).first)
        try await store.recordQuotaNotificationAccepted(notice)
        return notice
    }

    private func executeFixtureSQL(at path: String, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let database = handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
