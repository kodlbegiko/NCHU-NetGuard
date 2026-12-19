import DataStore
import Foundation
import TrafficEngine
import XCTest

final class LedgerCheckpointRecoveryTests: XCTestCase, @unchecked Sendable {
    func testFailedOpenCanRetryAndRecoverBufferedTrafficWithoutDoubleCounting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = directory.appendingPathComponent("fixture.sqlite")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var schedule = LedgerCheckpointSchedule()
        var ledger = ScopedDailyLedger()
        let day = "2026-12-18"
        let scope = "dormWired"
        ledger.startDay(day)
        ledger.record(scope: scope, bytes: .init(rx: 30, tx: 3))
        XCTAssertTrue(schedule.begin(at: 100))
        do {
            _ = try await SQLiteTrafficStore.openForCheckpoint(path: path.path)
            XCTFail("a directory in place of SQLite must reject the first open")
        } catch {
            schedule.finish(at: 101, outcome: .failed)
        }
        XCTAssertFalse(schedule.isDue(at: 105))
        ledger.record(scope: scope, bytes: .init(rx: 15, tx: 2))

        try FileManager.default.removeItem(at: path)
        let original = try await SQLiteTrafficStore.openForCheckpoint(path: path.path)
        try await original.upsertDaily(.init(dateKey: day, scope: scope, rxBytes: 100, txBytes: 20))

        XCTAssertTrue(schedule.begin(at: 106))
        let reopened = try await SQLiteTrafficStore.openForCheckpoint(path: path.path)
        let rows = try await reopened.fetchRowsForDate(day)
        let base = Dictionary(uniqueKeysWithValues: rows.map {
            ($0.scope, ScopedTrafficBytes(rx: $0.rxBytes, tx: $0.txBytes))
        })
        XCTAssertTrue(ledger.restore(dateKey: day, base: base))
        XCTAssertFalse(ledger.restore(dateKey: day, base: base))
        let write = try XCTUnwrap(ledger.pendingWrites.first)
        XCTAssertEqual(write.totals[scope], .init(rx: 145, tx: 25))
        try await reopened.upsertDailyMonotonicBatch(write.totals.map { scope, usage in
            DailyTrafficRow(dateKey: write.dateKey, scope: scope, rxBytes: usage.rx, txBytes: usage.tx)
        })
        ledger.acknowledge(write)
        schedule.finish(at: 107, outcome: .saved)
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
        let stored = try await original.fetchDaily(dateKey: day, scope: scope)
        XCTAssertEqual(stored?.rxBytes, 145)
        XCTAssertEqual(stored?.txBytes, 25)
        XCTAssertFalse(schedule.isDue(at: 166))
        XCTAssertTrue(schedule.isDue(at: 167))
    }

    func testRegularCadenceUsesElapsedTimeEvenWhenWallClockGoesBack() {
        var schedule = LedgerCheckpointSchedule()
        let wallClockAtLastSave = Date(timeIntervalSince1970: 10_000)
        let wallClockAfterSixtySeconds = wallClockAtLastSave.addingTimeInterval(-540)
        XCTAssertLessThan(wallClockAfterSixtySeconds.timeIntervalSince(wallClockAtLastSave), 0.0)

        XCTAssertTrue(schedule.begin(at: 1000))
        schedule.finish(at: 1000, outcome: .saved)
        XCTAssertFalse(schedule.begin(at: 1059))
        XCTAssertTrue(schedule.begin(at: 1060))
        XCTAssertFalse(schedule.begin(at: 1061, immediate: true))
    }

    func testFailureBackoffIsBoundedAndNewPendingWorkIsNotAFailure() {
        var schedule = LedgerCheckpointSchedule()
        var uptime = 100.0
        for delay in [5.0, 10.0, 20.0, 40.0, 60.0, 60.0] {
            XCTAssertTrue(schedule.begin(at: uptime))
            schedule.finish(at: uptime, outcome: .failed)
            XCTAssertFalse(schedule.isDue(at: uptime + delay - 0.5))
            uptime += delay
        }
        XCTAssertTrue(schedule.begin(at: uptime))
        schedule.finish(at: uptime, outcome: .morePending)
        uptime += 5
        XCTAssertTrue(schedule.begin(at: uptime))
        schedule.finish(at: uptime, outcome: .failed)
        XCTAssertTrue(schedule.isDue(at: uptime + 5))
        XCTAssertTrue(schedule.isDue(at: uptime - 10), "a clock-origin reset cannot stall checkpoints")
    }
}
