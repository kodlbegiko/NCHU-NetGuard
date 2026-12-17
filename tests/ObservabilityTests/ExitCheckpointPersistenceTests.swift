import DataStore
import Foundation
import TrafficEngine
import XCTest

final class ExitCheckpointPersistenceTests: XCTestCase {
    func testFinalCheckpointCanBeReadAfterOpeningASecondConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("ledger.sqlite").path
        let day = "2026-12-17"
        let first = try SQLiteTrafficStore(path: path)
        try await first.upsertDailyMonotonic(.init(dateKey: day, scope: "dormWired", rxBytes: 100, txBytes: 50))

        var ledger = ScopedDailyLedger()
        ledger.startDay(day)
        let saved = try await first.fetchRowsForDate(day)
        ledger.restore(dateKey: day, base: Dictionary(uniqueKeysWithValues: saved.map {
            ($0.scope, ScopedTrafficBytes(rx: $0.rxBytes, tx: $0.txBytes))
        }))
        // Bytes sampled after the last periodic checkpoint.
        ledger.record(scope: "dormWired", bytes: .init(rx: 9, tx: 3))
        for pending in ledger.pendingWrites {
            try await first.upsertDailyMonotonicBatch(pending.totals.map { scope, totals in
                .init(dateKey: pending.dateKey, scope: scope, rxBytes: totals.rx, txBytes: totals.tx)
            })
            ledger.acknowledge(pending)
        }
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
        let reopened = try SQLiteTrafficStore(path: path)
        let persisted = try await reopened.fetchDaily(dateKey: day, scope: "dormWired")
        XCTAssertEqual(persisted?.rxBytes, 109)
        XCTAssertEqual(persisted?.txBytes, 53)
    }
}
