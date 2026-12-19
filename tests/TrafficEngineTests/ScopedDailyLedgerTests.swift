import Foundation
import XCTest
@testable import TrafficEngine

final class ScopedDailyLedgerTests: XCTestCase {
    private let old = "2026-12-16"
    private let new = "2026-12-17"
    private let scope = "dormWired"

    func testReopeningAddsOnlyThisProcessDeltasAndRestoresOnce() throws {
        var ledger = ScopedDailyLedger()
        ledger.startDay(new)
        ledger.record(scope: scope, bytes: .init(rx: 10, tx: 2))
        XCTAssertTrue(ledger.needsRestore)
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
        XCTAssertTrue(ledger.restore(dateKey: new, base: [scope: .init(rx: 100, tx: 50)]))
        XCTAssertFalse(ledger.restore(dateKey: new, base: [scope: .init(rx: 100, tx: 50)]))

        let write = try XCTUnwrap(ledger.pendingWrites.first)
        XCTAssertEqual(write.dateKey, new)
        XCTAssertEqual(write.totals[scope], .init(rx: 110, tx: 52))
        ledger.acknowledge(write)
        XCTAssertTrue(ledger.pendingWrites.isEmpty)

        var reopened = ScopedDailyLedger()
        reopened.startDay(new)
        reopened.restore(dateKey: new, base: write.totals)
        XCTAssertEqual(reopened.totals[scope], .init(rx: 110, tx: 52))
        XCTAssertTrue(reopened.pendingWrites.isEmpty)
    }

    func testOldRestoreAndWriteFinishAfterRolloverWithoutChangingToday() throws {
        var ledger = ScopedDailyLedger()
        ledger.startDay(old)
        ledger.record(scope: scope, bytes: .init(rx: 10))
        ledger.startDay(new)
        ledger.record(scope: scope, bytes: .init(rx: 1, tx: 3))
        XCTAssertEqual(ledger.datesToRestore, [old, new])

        ledger.restore(dateKey: old, base: [scope: .init(rx: 100)])
        let oldWrite = try XCTUnwrap(ledger.pendingWrites.first)
        XCTAssertEqual(oldWrite.dateKey, old)
        XCTAssertEqual(oldWrite.totals[scope], .init(rx: 110))
        ledger.acknowledge(oldWrite)
        XCTAssertEqual(ledger.totals[scope], .init(rx: 1, tx: 3))
        XCTAssertEqual(ledger.datesToRestore, [new])

        ledger.restore(dateKey: new, base: [:])
        XCTAssertEqual(ledger.pendingWrites.map(\.dateKey), [new])
    }

    func testTrafficAccumulatedWhileWritingStillNeedsToBeSaved() throws {
        var ledger = ScopedDailyLedger()
        ledger.startDay(new)
        ledger.restore(dateKey: new, base: [:])
        ledger.record(scope: scope, bytes: .init(rx: 10))
        let write = try XCTUnwrap(ledger.pendingWrites.first)
        ledger.record(scope: scope, bytes: .init(rx: 11))
        ledger.acknowledge(write)
        XCTAssertEqual(ledger.pendingWrites.first?.totals[scope], .init(rx: 21))
    }

    func testEmptySampleAfterMidnightStartsANewLedgerWithoutCopyingPriorTotals() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let iso = ISO8601DateFormatter()
        iso.timeZone = utc
        let before = try XCTUnwrap(iso.date(from: "2026-12-16T23:59:55Z"))
        let after = before.addingTimeInterval(6)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let tracker = InterfaceCounterTracker(calendar: calendar)
        var ledger = ScopedDailyLedger()
        for (timestamp, uptime, raw) in [(before, 100.0, UInt64(1000)), (before.addingTimeInterval(2), 102, 1100)] {
            tracker.ingest([.init(interfaceName: "en0", rawRxBytes: raw, rawTxBytes: 0, capturedAt: timestamp, monotonicSeconds: uptime)], at: timestamp)
        }
        ledger.startDay(tracker.dateKey(for: before))
        ledger.restore(dateKey: old, base: [:])
        ledger.record(scope: scope, bytes: .init(rx: tracker.physicalTotals().rxBytes))

        let archive = try XCTUnwrap(tracker.ingest([], at: after))
        XCTAssertEqual(archive.dateKey, old)
        XCTAssertEqual(archive.physicalRxBytes, 100)
        XCTAssertEqual(tracker.physicalTotals().rxBytes, 0)
        XCTAssertTrue(tracker.lastSampleReadFailed)
        ledger.startDay(tracker.dateKey(for: after))
        ledger.restore(dateKey: new, base: [:])

        XCTAssertTrue(ledger.totals.isEmpty)
        XCTAssertEqual(ledger.pendingWrites.map(\.dateKey), [old])
        XCTAssertEqual(ledger.pendingWrites.first?.totals[scope], .init(rx: 100))
    }

    func testClosedEmptyDayDoesNotQueueUnnecessaryReadsOrWrites() {
        var ledger = ScopedDailyLedger()
        ledger.startDay(old)
        ledger.startDay(new)
        XCTAssertEqual(ledger.datesToRestore, [new])
        XCTAssertTrue(ledger.pendingWrites.isEmpty)
    }
}
