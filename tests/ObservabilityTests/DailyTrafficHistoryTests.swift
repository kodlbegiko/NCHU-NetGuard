import DataStore
import Foundation
import TrafficEngine
import XCTest

final class DailyTrafficHistoryTests: XCTestCase, @unchecked Sendable {
    func testLocalCalendarWindowCrossesDaylightSavingWithoutSkippingDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tracker = InterfaceCounterTracker(calendar: calendar)
        let afterMidnight = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 9, hour: 0, minute: 15
        )))
        let keys = tracker.recentDateKeys(endingAt: afterMidnight, limitDays: 3)
        XCTAssertEqual(keys, ["2026-03-07", "2026-03-08", "2026-03-09"])
        XCTAssertEqual(keys.last, tracker.dateKey(for: afterMidnight))
        XCTAssertEqual(
            tracker.recentDateKeys(endingAt: afterMidnight.addingTimeInterval(-1_800), limitDays: 3),
            ["2026-03-06", "2026-03-07", "2026-03-08"]
        )
    }

    func testDailyHistoryDistinguishesMissingDayFromRecordedZero() {
        let days = ["2026-12-27", "2026-12-28", "2026-12-29", "2026-12-30"]
        let history = DailyTrafficHistory(dateKeys: days, rows: [
            row("2026-12-27", "dormWired", 5, 6),
            row("2026-12-27", "unclassified", 2, 3),
            row("2026-12-27", CounterDayBoundary.unassignedScope, 20, 0),
            row("2026-12-29", CounterDayBoundary.unassignedScope, 12, 0),
            row("2026-12-30", "externalUnmetered", 0, 0),
            row("2026-12-31", "dormWired", 200, 0)
        ])
        XCTAssertEqual(history.dateKeys, days)
        XCTAssertEqual(history.recordedDays.map(\.dateKey), ["2026-12-27", "2026-12-30"])
        XCTAssertEqual(history.recordedDays.map(\.totalBytes), [16, 0])
        XCTAssertEqual(history.missingDayCount, 2)
    }

    func testDailyHistoryDoesNotWrapAStoredSumToZero() {
        let day = "2026-12-29"
        let history = DailyTrafficHistory(dateKeys: [day], rows: [
            row(day, "dormWired", UInt64.max, 0),
            row(day, "campusWifi", 1, 1)
        ])
        XCTAssertEqual(history.recordedDays.first?.totalBytes, UInt64.max)
    }

    func testSQLiteCalendarRangeAndCSVLeaveMissingDaysBlank() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        let old = row("2025-12-29", "dormWired", 99, 0)
        let first = row("2025-12-30", "dormWired", 7, 8)
        let zero = row("2026-12-28", "dormWired", 0, 0)
        let unresolved = row("2026-12-29", CounterDayBoundary.unassignedScope, 9, 10)
        let future = row("2026-12-30", "dormWired", 999, 0)
        try await store.upsertDailyMonotonicBatch([old, first, zero, unresolved, future])

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29)))
        let keys = InterfaceCounterTracker(calendar: calendar).recentDateKeys(endingAt: now, limitDays: 365)
        XCTAssertEqual(keys.count, 365)
        XCTAssertEqual(keys.first, "2025-12-30")
        XCTAssertEqual(keys.last, "2026-12-29")
        let start = try XCTUnwrap(keys.first)
        let end = try XCTUnwrap(keys.last)
        let dates = start...end
        let storedRows = try await store.fetchDailyRows(in: dates)
        XCTAssertEqual(storedRows, [unresolved, zero, first])

        let csv = try await store.exportDailyCSV(in: dates)
        XCTAssertEqual(csv, "date,scope,rx_bytes,tx_bytes,total_bytes\n"
                       + "2026-12-29,\(CounterDayBoundary.unassignedScope),9,10,19\n"
                       + "2026-12-28,dormWired,0,0,0\n"
                       + "2025-12-30,dormWired,7,8,15\n")
        let empty = try await store.exportDailyCSV(in: "2026-01-01"..."2026-01-13")
        XCTAssertNil(empty)
    }

    private func row(_ date: String, _ scope: String, _ rx: UInt64, _ tx: UInt64) -> DailyTrafficRow {
        DailyTrafficRow(dateKey: date, scope: scope, rxBytes: rx, txBytes: tx)
    }
}
