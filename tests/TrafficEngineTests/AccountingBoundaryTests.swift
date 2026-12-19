import Foundation
import TrafficEngine
import XCTest

final class AccountingBoundaryTests: XCTestCase {
    func testMissingSamplesPreserveCrossDayAmbiguityPerInterface() {
        var boundary = CounterDayBoundary()
        XCTAssertTrue(boundary.interfacesCrossingDay(endingOn: "2026-12-17", sampledInterfaces: ["en0"]).isEmpty)
        XCTAssertTrue(boundary.interfacesCrossingDay(endingOn: "2026-12-18", sampledInterfaces: []).isEmpty)
        XCTAssertEqual(boundary.interfacesCrossingDay(endingOn: "2026-12-18", sampledInterfaces: ["en0", "en5"]), ["en0"])
        XCTAssertTrue(boundary.interfacesCrossingDay(endingOn: "2026-12-18", sampledInterfaces: ["en0", "en5"]).isEmpty)
    }

    func testSeparatelyRecordedCrossDayTrafficDoesNotEnterScopedQuota() throws {
        var ledger = ScopedDailyLedger()
        ledger.startDay("2026-12-18")
        ledger.restore(dateKey: "2026-12-18", base: [:])
        ledger.record(scope: CounterDayBoundary.unassignedScope, bytes: .init(rx: 500, tx: 20))
        ledger.record(scope: "dormWired", bytes: .init(rx: 70, tx: 30))
        let write = try XCTUnwrap(ledger.pendingWrites.first)
        XCTAssertEqual(write.totals[CounterDayBoundary.unassignedScope]?.rx, 500)
        XCTAssertEqual(write.totals["dormWired"]?.rx, 70)
    }

    func testOnlyOneQuitReplyAndLaterSaveCannotCompleteANewQuit() throws {
        var gate = LedgerTerminationGate()
        let first = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.begin())
        XCTAssertTrue(gate.finish(first))
        let retry = try XCTUnwrap(gate.begin())
        XCTAssertFalse(gate.finish(first))
        XCTAssertTrue(gate.finish(retry))
        XCTAssertFalse(gate.finish(retry))
    }
}
