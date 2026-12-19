import DataStore
import Foundation
import SQLite3
import XCTest

final class NotificationSchemaMigrationTests: XCTestCase {
    func testSchemaTwoUpgradePreservesTrafficAndAuditMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path
        try writeLegacyFixture(at: path)

        let store = try SQLiteTrafficStore(path: path)
        let version = try await store.schemaVersion()
        let daily = try await store.fetchDaily(dateKey: "2026-12-17", scope: "dormWired")
        let audits = try await store.fetchRecentAuditEvents(limit: 1)
        XCTAssertEqual(version, SQLiteTrafficStore.currentSchemaVersion)
        XCTAssertEqual(daily?.rxBytes, 300)
        XCTAssertEqual(daily?.txBytes, 40)
        XCTAssertEqual(audits.first?.metadata["test"], "retained")
    }

    private func writeLegacyFixture(at path: String) throws {
        var value: OpaquePointer?
        guard sqlite3_open(path, &value) == SQLITE_OK, let database = value else {
            if let value { sqlite3_close(value) }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_close(database) }
        let legacy = """
            CREATE TABLE traffic_daily (
              date_key TEXT NOT NULL, scope TEXT NOT NULL, rx_bytes INTEGER NOT NULL, tx_bytes INTEGER NOT NULL,
              updated_at TEXT NOT NULL, PRIMARY KEY (date_key, scope)
            );
            INSERT INTO traffic_daily VALUES ('2026-12-17', 'dormWired', 300, 40, '2026-12-17T10:00:00Z');
            CREATE TABLE event_audit (
              id TEXT PRIMARY KEY, timestamp TEXT NOT NULL, category TEXT NOT NULL, reason TEXT NOT NULL,
              outcome TEXT NOT NULL, redacted INTEGER NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}'
            );
            INSERT INTO event_audit VALUES ('a', '2026-12-17T10:00:00Z', 'traffic', 'fixture', 'observed', 1, '{"test":"retained"}');
            PRAGMA user_version=2;
            """
        guard sqlite3_exec(database, legacy, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
