import Foundation
import NetGuardCore
import SQLite3
import TrafficEngine

public struct DailyTrafficRow: Codable, Sendable, Equatable {
    public let dateKey: String
    public let scope: String
    public let rxBytes: UInt64
    public let txBytes: UInt64

    public var totalBytes: UInt64 { rxBytes &+ txBytes }

    public init(dateKey: String, scope: String, rxBytes: UInt64, txBytes: UInt64) {
        self.dateKey = dateKey
        self.scope = scope
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

private final class SQLiteHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { sqlite3_close(pointer) }
}

/// SQLite-backed local traffic and audit store with schema migrations, range views (7/30/90/365d),
/// CSV export, retention pruning, and full deletion (ROADMAP R4.5).
public actor SQLiteTrafficStore {
    public static let currentSchemaVersion: Int32 = 4
    public static let defaultMaxAuditEvents: Int = 1000

    private let dbPath: String
    private let handle: SQLiteHandle
    private var db: OpaquePointer { handle.pointer }

    public init(path: String) throws {
        self.dbPath = path
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        var rawHandle: OpaquePointer?
        let rc = sqlite3_open(path, &rawHandle)
        guard rc == SQLITE_OK, let opened = rawHandle else {
            let msg = rawHandle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed"
            if let h = rawHandle { sqlite3_close(h) }
            throw NetGuardError.snapshotCorrupted(path: "\(path): \(msg)")
        }
        self.handle = SQLiteHandle(opened)
        try Self.migrate(db: opened)
    }

    /// Open or migrate local history away from the main actor, including during a retry.
    public static func openForCheckpoint(path: String) async throws -> SQLiteTrafficStore {
        try await Task.detached(priority: .utility) {
            try SQLiteTrafficStore(path: path)
        }.value
    }

    private static func migrate(db: OpaquePointer) throws {
        try exec(db: db, sql: "PRAGMA journal_mode=WAL; PRAGMA cache_size=-1024;")
        let version = try queryUserVersion(db: db)
        if version < 1 {
            try exec(db: db, sql: """
                CREATE TABLE IF NOT EXISTS traffic_daily (
                    date_key TEXT NOT NULL,
                    scope TEXT NOT NULL,
                    rx_bytes INTEGER NOT NULL,
                    tx_bytes INTEGER NOT NULL,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (date_key, scope)
                );
                CREATE TABLE IF NOT EXISTS event_audit (
                    id TEXT PRIMARY KEY,
                    timestamp TEXT NOT NULL,
                    category TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    outcome TEXT NOT NULL,
                    redacted INTEGER NOT NULL,
                    metadata_json TEXT NOT NULL DEFAULT '{}'
                );
                CREATE INDEX IF NOT EXISTS idx_event_audit_timestamp ON event_audit(timestamp DESC);
                PRAGMA user_version = 2;
            """)
        } else if version < 2 {
            try exec(db: db, sql: """
                ALTER TABLE event_audit ADD COLUMN metadata_json TEXT NOT NULL DEFAULT '{}';
                CREATE INDEX IF NOT EXISTS idx_event_audit_timestamp ON event_audit(timestamp DESC);
                PRAGMA user_version = 2;
            """)
        } else {
            try exec(db: db, sql: "CREATE INDEX IF NOT EXISTS idx_event_audit_timestamp ON event_audit(timestamp DESC);")
        }
        if version < 3 {
            try exec(db: db, sql: """
                CREATE TABLE IF NOT EXISTS quota_notification_watermark (
                    lane_id TEXT PRIMARY KEY,
                    date_key TEXT NOT NULL,
                    accepted_percent INTEGER NOT NULL CHECK(accepted_percent IN (70,85,95))
                );
                CREATE INDEX IF NOT EXISTS idx_quota_notification_date ON quota_notification_watermark(date_key);
                PRAGMA user_version = 3;
            """)
        }
        if version < 4 {
            try exec(db: db, sql: """
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS legacy_auto_import_block (
                    id INTEGER PRIMARY KEY CHECK(id = 1)
                );
                PRAGMA user_version = 4;
                COMMIT;
            """)
        }
    }

    private static func queryUserVersion(db: OpaquePointer) throws -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: "PRAGMA user_version")
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int(stmt, 0)
        }
        return 0
    }

    private static func exec(db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "sqlite3_exec error"
            sqlite3_free(errMsg)
            throw NetGuardError.snapshotCorrupted(path: detail)
        }
    }

    public func schemaVersion() throws -> Int32 {
        try Self.queryUserVersion(db: db)
    }

    /// Monotonic upsert: never regresses an existing day's rx/tx down to 0 on app restart.
    public func upsertDailyMonotonic(_ row: DailyTrafficRow, updatedAt: Date = Date()) throws {
        let sql = """
            INSERT INTO traffic_daily (date_key, scope, rx_bytes, tx_bytes, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(date_key, scope) DO UPDATE SET
                rx_bytes = MAX(traffic_daily.rx_bytes, excluded.rx_bytes),
                tx_bytes = MAX(traffic_daily.tx_bytes, excluded.tx_bytes),
                updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let iso = ISO8601DateFormatter().string(from: updatedAt)
        sqlite3_bind_text(stmt, 1, row.dateKey, -1, transient)
        sqlite3_bind_text(stmt, 2, row.scope, -1, transient)
        sqlite3_bind_int64(stmt, 3, Int64(bitPattern: row.rxBytes))
        sqlite3_bind_int64(stmt, 4, Int64(bitPattern: row.txBytes))
        sqlite3_bind_text(stmt, 5, iso, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    /// Saves all scopes for a dated ledger snapshot atomically.
    public func upsertDailyMonotonicBatch(_ rows: [DailyTrafficRow]) throws {
        guard !rows.isEmpty else { return }
        try Self.exec(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            let updatedAt = Date()
            for row in rows { try upsertDailyMonotonic(row, updatedAt: updatedAt) }
            try Self.exec(db: db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func fetchDaily(dateKey: String, scope: String) throws -> DailyTrafficRow? {
        let sql = "SELECT date_key, scope, rx_bytes, tx_bytes FROM traffic_daily WHERE date_key = ?1 AND scope = ?2 LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, dateKey, -1, transient)
        sqlite3_bind_text(stmt, 2, scope, -1, transient)
        if sqlite3_step(stmt) == SQLITE_ROW {
            let dk = String(cString: sqlite3_column_text(stmt, 0))
            let sc = String(cString: sqlite3_column_text(stmt, 1))
            let rx = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
            let tx = UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
            return DailyTrafficRow(dateKey: dk, scope: sc, rxBytes: rx, txBytes: tx)
        }
        return nil
    }

    public func fetchRowsForDate(_ dateKey: String) throws -> [DailyTrafficRow] {
        let sql = "SELECT date_key, scope, rx_bytes, tx_bytes FROM traffic_daily WHERE date_key = ?1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, dateKey, -1, transient)
        var rows: [DailyTrafficRow] = []
        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw NetGuardError.snapshotCorrupted(path: dbPath) }
            let dk = String(cString: sqlite3_column_text(stmt, 0))
            let sc = String(cString: sqlite3_column_text(stmt, 1))
            let rx = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
            let tx = UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
            rows.append(DailyTrafficRow(dateKey: dk, scope: sc, rxBytes: rx, txBytes: tx))
        }
    }

    public func upsertDaily(_ row: DailyTrafficRow, updatedAt: Date = Date()) throws {
        let sql = """
            INSERT INTO traffic_daily (date_key, scope, rx_bytes, tx_bytes, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(date_key, scope) DO UPDATE SET
                rx_bytes = excluded.rx_bytes,
                tx_bytes = excluded.tx_bytes,
                updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let iso = ISO8601DateFormatter().string(from: updatedAt)
        sqlite3_bind_text(stmt, 1, row.dateKey, -1, transient)
        sqlite3_bind_text(stmt, 2, row.scope, -1, transient)
        sqlite3_bind_int64(stmt, 3, Int64(bitPattern: row.rxBytes))
        sqlite3_bind_int64(stmt, 4, Int64(bitPattern: row.txBytes))
        sqlite3_bind_text(stmt, 5, iso, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    public func fetchRecentDays(limitDays: Int, scope: String? = nil) throws -> [DailyTrafficRow] {
        // Limit by DISTINCT date_key so multi-scope days do not truncate the day window (P1-10)
        let sql: String
        if scope != nil {
            sql = """
                SELECT date_key, scope, rx_bytes, tx_bytes
                FROM traffic_daily
                WHERE scope = ?1
                  AND date_key IN (
                      SELECT DISTINCT date_key FROM traffic_daily WHERE scope = ?1 ORDER BY date_key DESC LIMIT ?2
                  )
                ORDER BY date_key DESC, scope ASC;
            """
        } else {
            sql = """
                SELECT date_key, scope, rx_bytes, tx_bytes
                FROM traffic_daily
                WHERE date_key IN (
                    SELECT DISTINCT date_key FROM traffic_daily ORDER BY date_key DESC LIMIT ?1
                )
                ORDER BY date_key DESC, scope ASC;
            """
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let scope {
            sqlite3_bind_text(stmt, 1, scope, -1, transient)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limitDays)))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limitDays)))
        }

        return try readDailyRows(stmt)
    }

    /// Calendar window, rather than the last N stored dates. Empty days do not widen it.
    public func fetchDailyRows(in dates: ClosedRange<String>) throws -> [DailyTrafficRow] {
        let sql = """
            SELECT date_key, scope, rx_bytes, tx_bytes FROM traffic_daily
            WHERE date_key BETWEEN ?1 AND ?2 ORDER BY date_key DESC, scope ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, dates.lowerBound, -1, transient)
        sqlite3_bind_text(stmt, 2, dates.upperBound, -1, transient)
        return try readDailyRows(stmt)
    }

    private func readDailyRows(_ stmt: OpaquePointer?) throws -> [DailyTrafficRow] {
        var rows: [DailyTrafficRow] = []
        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw NetGuardError.snapshotCorrupted(path: dbPath) }
            let dateKey = String(cString: sqlite3_column_text(stmt, 0))
            let rowScope = String(cString: sqlite3_column_text(stmt, 1))
            let rx = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
            let tx = UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
            rows.append(DailyTrafficRow(dateKey: dateKey, scope: rowScope, rxBytes: rx, txBytes: tx))
        }
    }

    public func exportDailyCSV(limitDays: Int = 365) throws -> String {
        Self.renderDailyCSV(try fetchRecentDays(limitDays: limitDays))
    }

    /// Returns nil for an empty window so the UI need not replace the clipboard with a header.
    public func exportDailyCSV(in dates: ClosedRange<String>) throws -> String? {
        let rows = try fetchDailyRows(in: dates)
        return rows.isEmpty ? nil : Self.renderDailyCSV(rows)
    }

    private static func renderDailyCSV(_ rows: [DailyTrafficRow]) -> String {
        var lines = ["date,scope,rx_bytes,tx_bytes,total_bytes"]
        for r in rows {
            lines.append("\(r.dateKey),\(r.scope),\(r.rxBytes),\(r.txBytes),\(r.totalBytes)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func pruneOlderThan(cutoffDateKey: String) throws {
        try withRetentionTransaction {
            try pruneDatedRows(cutoffDateKey: cutoffDateKey)
        }
    }

    /// A user-triggered cleanup succeeds only if traffic, notification history and audit retention all succeed.
    public func applyRetentionPolicy(cutoffDateKey: String, keepLatestAuditEvents: Int = defaultMaxAuditEvents) throws {
        try withRetentionTransaction {
            try pruneDatedRows(cutoffDateKey: cutoffDateKey)
            try pruneAuditEvents(keepLatest: keepLatestAuditEvents)
        }
    }

    private func withRetentionTransaction(_ prune: () throws -> Void) throws {
        try Self.exec(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            try prune()
            try Self.exec(db: db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    private func pruneDatedRows(cutoffDateKey: String) throws {
        for sql in ["DELETE FROM traffic_daily WHERE date_key < ?1;",
                    "DELETE FROM quota_notification_watermark WHERE date_key < ?1;"] {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw NetGuardError.snapshotCorrupted(path: dbPath)
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, cutoffDateKey, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw NetGuardError.snapshotCorrupted(path: dbPath)
            }
        }
    }

    /// Highest macOS-enqueued tier for this day, ledger and direction (not proof of banner presentation).
    public func acceptedQuotaNotificationLevel(for candidate: QuotaNotificationCandidate) throws -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT accepted_percent FROM quota_notification_watermark WHERE lane_id = ?1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, candidate.laneID, -1, transient)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return Int(sqlite3_column_int(stmt, 0))
        case SQLITE_DONE: return 0
        default: throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    public func recordQuotaNotificationAccepted(_ candidate: QuotaNotificationCandidate, level: Int? = nil) throws {
        let percent = level ?? candidate.percent
        guard QuotaNotificationPlanner.tiers.contains(percent) else { return }
        let sql = """
            INSERT INTO quota_notification_watermark (lane_id, date_key, accepted_percent)
            VALUES (?1, ?2, ?3)
            ON CONFLICT(lane_id) DO UPDATE SET accepted_percent =
                MAX(quota_notification_watermark.accepted_percent, excluded.accepted_percent);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, candidate.laneID, -1, transient)
        sqlite3_bind_text(stmt, 2, candidate.dayKey, -1, transient)
        sqlite3_bind_int(stmt, 3, Int32(percent))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    /// Automatic migration is allowed only when this SQLite ledger has no durable erase block.
    /// Retain an older installation's suppression preference when first observed after upgrading.
    public func canAutomaticallyImportLegacyState(previouslySuppressed: Bool) throws -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT id FROM legacy_auto_import_block WHERE id = 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let result = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        switch result {
        case SQLITE_ROW: return false
        case SQLITE_DONE:
            if previouslySuppressed { try blockAutomaticLegacyImport() }
            return !previouslySuppressed
        default: throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    private func blockAutomaticLegacyImport() throws {
        try Self.exec(db: db, sql: "INSERT OR IGNORE INTO legacy_auto_import_block(id) VALUES (1);")
    }

    public func deleteAllData() throws {
        // Clear the history and stop automatic re-import in the same transaction.
        try Self.exec(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            try Self.exec(db: db, sql: "DELETE FROM traffic_daily; DELETE FROM event_audit; DELETE FROM quota_notification_watermark;")
            try blockAutomaticLegacyImport()
            try Self.exec(db: db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Persists a redacted `EventRecord` (including `metadata` JSON) into `event_audit` and enforces bounded retention (N7 & M3).
    public func appendAuditEvent(_ event: EventRecord, keepLatest: Int = SQLiteTrafficStore.defaultMaxAuditEvents) throws {
        let sql = """
            INSERT OR REPLACE INTO event_audit (id, timestamp, category, reason, outcome, redacted, metadata_json)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let iso = ISO8601DateFormatter().string(from: event.timestamp)
        let metadataJSON: String
        if let encoded = try? JSONEncoder().encode(event.metadata),
           let str = String(data: encoded, encoding: .utf8) {
            metadataJSON = str
        } else {
            metadataJSON = "{}"
        }
        sqlite3_bind_text(stmt, 1, event.id, -1, transient)
        sqlite3_bind_text(stmt, 2, iso, -1, transient)
        sqlite3_bind_text(stmt, 3, event.category.rawValue, -1, transient)
        sqlite3_bind_text(stmt, 4, event.reason, -1, transient)
        sqlite3_bind_text(stmt, 5, event.outcome.rawValue, -1, transient)
        sqlite3_bind_int(stmt, 6, event.redacted ? 1 : 0)
        sqlite3_bind_text(stmt, 7, metadataJSON, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        if keepLatest > 0 {
            try pruneAuditEvents(keepLatest: keepLatest)
        }
    }

    public func pruneAuditEvents(keepLatest: Int = SQLiteTrafficStore.defaultMaxAuditEvents) throws {
        let sql = """
            DELETE FROM event_audit
            WHERE id NOT IN (
                SELECT id FROM event_audit ORDER BY timestamp DESC LIMIT ?1
            );
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        sqlite3_bind_int(stmt, 1, Int32(max(1, keepLatest)))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
    }

    public func fetchRecentAuditEvents(limit: Int = 50) throws -> [EventRecord] {
        let sql = "SELECT id, timestamp, category, reason, outcome, redacted, metadata_json FROM event_audit ORDER BY timestamp DESC LIMIT ?1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NetGuardError.snapshotCorrupted(path: dbPath)
        }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        let isoFormatter = ISO8601DateFormatter()
        let decoder = JSONDecoder()
        var events: [EventRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let tsStr = String(cString: sqlite3_column_text(stmt, 1))
            guard let parsedTimestamp = isoFormatter.date(from: tsStr) else {
                // M3: Never silently fabricate Date() on corrupt audit timestamps
                throw NetGuardError.snapshotCorrupted(path: "\(dbPath): invalid audit timestamp '\(tsStr)'")
            }
            let catStr = String(cString: sqlite3_column_text(stmt, 2))
            let reason = String(cString: sqlite3_column_text(stmt, 3))
            let outStr = String(cString: sqlite3_column_text(stmt, 4))
            let redacted = sqlite3_column_int(stmt, 5) != 0
            let metaStr = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? "{}"
            let metadata = (try? decoder.decode([String: String].self, from: Data(metaStr.utf8))) ?? [:]
            events.append(
                EventRecord(
                    id: id,
                    timestamp: parsedTimestamp,
                    category: EventCategory(rawValue: catStr) ?? .security,
                    reason: reason,
                    outcome: EventOutcome(rawValue: outStr) ?? .unknown,
                    redacted: redacted,
                    metadata: metadata
                )
            )
        }
        return events
    }
}
