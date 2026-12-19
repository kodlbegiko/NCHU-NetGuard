import DataStore
import Foundation
import NetGuardCore
import SQLite3
import TrafficEngine
import XCTest

final class LegacyAutoImportBlockTests: XCTestCase, @unchecked Sendable {
    private let date = "2026-12-17"
    private let history = DailyTrafficRow(dateKey: "2026-12-17", scope: "dormWired", rxBytes: 1234, txBytes: 56)

    func testSuccessfulEraseBlocksAutomaticImportAcrossReopenWithoutPreferences() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let original = try SQLiteTrafficStore(path: path)
        let allowed = try await original.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        XCTAssertTrue(allowed)
        try await original.upsertDaily(history)
        try await original.deleteAllData()

        // Deliberately reopen without any UserDefaults or post-erase App callbacks.
        let reopened = try SQLiteTrafficStore(path: path)
        let blocked = try await reopened.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        let noTraffic = try await reopened.fetchDaily(dateKey: date, scope: "dormWired")
        XCTAssertFalse(blocked)
        XCTAssertNil(noTraffic)

        // A confirmed manual import can still write once, but does not re-enable automatic imports.
        try await reopened.upsertDailyMonotonicBatch([history])
        let afterManual = try await reopened.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        let manualRows = try await reopened.fetchRowsForDate(date)
        XCTAssertEqual(manualRows, [history])
        XCTAssertFalse(afterManual)

        try await reopened.pruneOlderThan(cutoffDateKey: "2026-12-18")
        let afterPrune = try await reopened.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        XCTAssertFalse(afterPrune)
    }

    func testOldSuppressionPreferenceIsCapturedDurably() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteTrafficStore(path: path)
        let initial = try await store.canAutomaticallyImportLegacyState(previouslySuppressed: true)
        XCTAssertFalse(initial)
        let reopening = try SQLiteTrafficStore(path: path)
        let withoutPreferences = try await reopening.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        XCTAssertFalse(withoutPreferences)
    }

    func testMarkerWriteFailureRollsBackTheErase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteTrafficStore(path: path)
        try await store.upsertDaily(history)
        let notice = try XCTUnwrap(QuotaNotificationPlanner.candidates(
            dayKey: date, profile: .nchuDormWiredBaseline, used: .init(rx: .max), freshness: .fresh
        ).first)
        try await store.recordQuotaNotificationAccepted(notice)
        try await store.appendAuditEvent(EventRecord(id: "fixture", timestamp: Date(timeIntervalSince1970: 1),
                                                     category: .traffic, reason: "fixture", outcome: .observed))
        try executeFixtureSQL(at: path, """
            CREATE TRIGGER fixture_reject_block BEFORE INSERT ON legacy_auto_import_block
            BEGIN SELECT RAISE(ABORT, 'fixture policy write failed'); END;
            """)
        do {
            try await store.deleteAllData()
            XCTFail("a failed import-policy write must roll back the erase")
        } catch {
            let stillAllowed = try await store.canAutomaticallyImportLegacyState(previouslySuppressed: false)
            let retainedRows = try await store.fetchRowsForDate(date)
            let retainedNotice = try await store.acceptedQuotaNotificationLevel(for: notice)
            let retainedAudit = try await store.fetchRecentAuditEvents()
            XCTAssertTrue(stillAllowed)
            XCTAssertEqual(retainedRows, [history])
            XCTAssertEqual(retainedNotice, 95)
            XCTAssertEqual(retainedAudit.map(\.id), ["fixture"])
        }
    }

    func testSchemaThreeMigrationPreservesTrafficAndNoticeWatermark() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("v3.sqlite").path
        let notice = try XCTUnwrap(QuotaNotificationPlanner.candidates(
            dayKey: date, profile: .nchuDormWiredBaseline, used: .init(rx: .max), freshness: .fresh
        ).first)
        try executeFixtureSQL(at: path, """
            CREATE TABLE traffic_daily (date_key TEXT NOT NULL, scope TEXT NOT NULL, rx_bytes INTEGER NOT NULL,
                tx_bytes INTEGER NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY (date_key, scope));
            INSERT INTO traffic_daily VALUES ('2026-12-17', 'dormWired', 1234, 56, '2026-12-17T00:00:00Z');
            CREATE TABLE event_audit (id TEXT PRIMARY KEY, timestamp TEXT NOT NULL, category TEXT NOT NULL,
                reason TEXT NOT NULL, outcome TEXT NOT NULL, redacted INTEGER NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
            CREATE TABLE quota_notification_watermark (lane_id TEXT PRIMARY KEY, date_key TEXT NOT NULL,
                accepted_percent INTEGER NOT NULL CHECK(accepted_percent IN (70,85,95)));
            INSERT INTO quota_notification_watermark VALUES ('\(notice.laneID)', '2026-12-17', 95);
            PRAGMA user_version = 3;
            """)
        let migrated = try SQLiteTrafficStore(path: path)
        let version = try await migrated.schemaVersion()
        let migratedRows = try await migrated.fetchRowsForDate(date)
        let previousNotice = try await migrated.acceptedQuotaNotificationLevel(for: notice)
        let allowed = try await migrated.canAutomaticallyImportLegacyState(previouslySuppressed: false)
        XCTAssertEqual(version, 4)
        XCTAssertEqual(migratedRows, [history])
        XCTAssertEqual(previousNotice, 95)
        XCTAssertTrue(allowed)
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
