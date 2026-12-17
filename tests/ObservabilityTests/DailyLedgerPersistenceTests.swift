import DataStore
import Foundation
import TrafficEngine
import XCTest

final class DailyLedgerPersistenceTests: XCTestCase {
    func testRolloverAndRestartPersistByTheSnapshotDate() async throws {
        let old = "2026-12-16"
        let new = "2026-12-17"
        let wired = "dormWired"
        let wifi = "campusWifi"
        let store = try SQLiteTrafficStore(path: ":memory:")
        try await store.upsertDailyMonotonicBatch([
            .init(dateKey: old, scope: wired, rxBytes: 100, txBytes: 60),
            .init(dateKey: old, scope: wifi, rxBytes: 80, txBytes: 10)
        ])
        var ledger = ScopedDailyLedger()
        ledger.startDay(old)
        ledger.record(scope: wired, bytes: .init(rx: 12, tx: 5))
        ledger.record(scope: wifi, bytes: .init(rx: 2, tx: 5))
        ledger.startDay(new)

        // Restore only after the date has changed. The old base and new counters stay separate.
        for key in ledger.datesToRestore {
            let rows = try await store.fetchRowsForDate(key)
            ledger.restore(dateKey: key, base: Dictionary(uniqueKeysWithValues: rows.map {
                ($0.scope, ScopedTrafficBytes(rx: $0.rxBytes, tx: $0.txBytes))
            }))
        }

        let write = try XCTUnwrap(ledger.pendingWrites.first)
        XCTAssertEqual(write.dateKey, old)
        let rows = write.totals.map { scope, totals in
            DailyTrafficRow(dateKey: write.dateKey, scope: scope, rxBytes: totals.rx, txBytes: totals.tx)
        }
        try await store.upsertDailyMonotonicBatch(rows)
        try await store.upsertDailyMonotonicBatch(rows) // A retried write must not duplicate any bytes.
        ledger.acknowledge(write)

        let storedOld = try await store.fetchRowsForDate(old)
        let storedNew = try await store.fetchRowsForDate(new)
        XCTAssertEqual(storedOld.first { $0.scope == wired }?.rxBytes, 112)
        XCTAssertEqual(storedOld.first { $0.scope == wired }?.txBytes, 65)
        XCTAssertEqual(storedOld.first { $0.scope == wifi }?.rxBytes, 82)
        XCTAssertTrue(storedNew.isEmpty)
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
    }
}
