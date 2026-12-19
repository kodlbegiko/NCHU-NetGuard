import DataStore
import Foundation
import SQLite3
import TrafficEngine
import XCTest

final class LocalHistoryMaintenanceTests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testFailedEraseKeepsPendingTrafficAndSuccessfulRetryResetsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteTrafficStore(path: path)
        let day = "2026-12-18"
        let scope = "dormWired"
        try await store.upsertDaily(DailyTrafficRow(dateKey: day, scope: scope, rxBytes: 100, txBytes: 20))

        var ledger = ScopedDailyLedger()
        ledger.startDay(day)
        ledger.restore(dateKey: day, base: [scope: .init(rx: 100, tx: 20)])
        ledger.record(scope: scope, bytes: .init(rx: 45))
        let pending = ledger.pendingWrites
        XCTAssertEqual(pending.first?.totals[scope]?.rx, 145)

        let maintenance = LocalHistoryMaintenance()
        try executeFixtureSQL(at: path, """
            CREATE TRIGGER fixture_reject_erase BEFORE DELETE ON traffic_daily
            BEGIN SELECT RAISE(ABORT, 'fixture erase failed'); END;
            """)
        do {
            try await maintenance.perform(.eraseHistory, work: {
                try await store.deleteAllData()
            }, committed: {
                ledger = ScopedDailyLedger()
            })
            XCTFail("a rejected erase must not succeed")
        } catch {
            let durable = try await store.fetchDaily(dateKey: day, scope: scope)
            XCTAssertEqual(durable?.rxBytes, 100)
            XCTAssertEqual(ledger.pendingWrites, pending)
            XCTAssertNil(maintenance.activeOperation)
        }

        try executeFixtureSQL(at: path, "DROP TRIGGER fixture_reject_erase;")
        let erased = try await maintenance.perform(.eraseHistory, work: {
            try await store.deleteAllData()
            XCTAssertEqual(ledger.pendingWrites, pending)
        }, committed: {
            ledger = ScopedDailyLedger()
        })
        let durable = try await store.fetchDaily(dateKey: day, scope: scope)
        XCTAssertTrue(erased)
        XCTAssertNil(durable)
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
        XCTAssertNil(maintenance.activeOperation)
    }

    @MainActor
    func testEraseDrainsExistingWriterAndRejectsConflictingWork() async throws {
        let maintenance = LocalHistoryMaintenance(maxDrainWait: .seconds(20))
        var order: [String] = []
        XCTAssertTrue(maintenance.beginWrite())

        let erase = Task { @MainActor in
            try await maintenance.perform(.eraseHistory, work: {
                order.append("database")
            }, committed: {
                order.append("reset")
            })
        }
        // The coordinator publishes its operation before suspending on the outstanding writer.
        let clock = ContinuousClock()
        let waitDeadline = clock.now.advanced(by: .seconds(2))
        while maintenance.activeOperation == nil && clock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(maintenance.activeOperation, .eraseHistory)
        XCTAssertFalse(maintenance.beginWrite())
        let imported = try await maintenance.perform(.importLegacy, work: {
            XCTFail("must not import during erase")
        })
        let pruned = try await maintenance.perform(.pruneHistory, work: {
            XCTFail("must not prune during erase")
        })
        XCTAssertFalse(imported)
        XCTAssertFalse(pruned)
        XCTAssertEqual(order, [])
        order.append("outstanding write")
        maintenance.endWrite()
        let erased = try await erase.value
        XCTAssertTrue(erased)
        XCTAssertEqual(order, ["outstanding write", "database", "reset"])
        XCTAssertNil(maintenance.activeOperation)
        if maintenance.beginWrite() {
            maintenance.endWrite()
        } else {
            XCTFail("writes must resume")
        }
    }

    @MainActor
    func testDrainTimeoutDoesNotStartDatabaseEraseOrMemoryReset() async throws {
        let maintenance = LocalHistoryMaintenance(maxDrainWait: .zero)
        XCTAssertTrue(maintenance.beginWrite())
        defer { maintenance.endWrite() }
        do {
            try await maintenance.perform(.eraseHistory, work: {
                XCTFail("must not erase without draining writers")
            }, committed: {
                XCTFail("must not reset without a committed erase")
            })
            XCTFail("expected drain timeout")
        } catch LocalHistoryMaintenanceError.pendingWrites {
            XCTAssertNil(maintenance.activeOperation)
        }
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
