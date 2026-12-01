import XCTest
@testable import NetGuardCore
@testable import NetGuardData
@testable import NetGuardTraffic
@testable import NetGuardWorkflow

final class SleepWakeAndFaultInjectionTests: XCTestCase {
    func testSleepWakeResetInventsZeroBytesAndClearsStaleForecast() {
        var power = WorkflowPowerGuard()
        var accumulator = ScopedCounterAccumulator()
        var ledger = DailyTrafficLedger()
        var prediction = PredictionEngine()

        let s1 = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 1_000, sent: 500),
            scope: .dorm, identity: "wired|10.0.0.2", counterGeneration: "gen-1"
        )
        let s2 = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 2_000, sent: 900),
            scope: .dorm, identity: "wired|10.0.0.2", counterGeneration: "gen-1"
        )
        _ = accumulator.ingest([s1], day: "2026-12-02", uptime: 10)
        let d2 = accumulator.ingest([s2], day: "2026-12-02", uptime: 11)
        XCTAssertEqual(d2["en8"]?.delta.quality, .measured)
        XCTAssertTrue(ledger.add(scope: .dorm, received: d2["en8"]!.delta.received, sent: d2["en8"]!.delta.sent))
        prediction.append(TrafficRateSample(seconds: 1, received: 1_000, sent: 400))

        // Simulate system sleep: generation advances, sampling pauses, accumulator and forecast reset.
        let genBefore = power.generation
        XCTAssertTrue(power.systemSleep())
        XCTAssertFalse(power.allowsSampling)
        XCTAssertGreaterThan(power.generation, genBefore)
        accumulator.reset()
        prediction.reset()

        // Wake after counter jumped by +50_000 / +20_000 during sleep.
        XCTAssertTrue(power.systemWake())
        XCTAssertTrue(power.allowsSampling)
        let afterWake1 = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 52_000, sent: 20_900),
            scope: .dorm, identity: "wired|10.0.0.2", counterGeneration: "gen-1"
        )
        let w1 = accumulator.ingest([afterWake1], day: "2026-12-02", uptime: 400)
        XCTAssertNotEqual(w1["en8"]?.delta.quality, .measured)
        XCTAssertEqual(w1["en8"]?.delta.received, 0)
        XCTAssertEqual(w1["en8"]?.delta.sent, 0)

        let afterWake2 = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 52_300, sent: 21_000),
            scope: .dorm, identity: "wired|10.0.0.2", counterGeneration: "gen-1"
        )
        let w2 = accumulator.ingest([afterWake2], day: "2026-12-02", uptime: 401)
        XCTAssertEqual(w2["en8"]?.delta.quality, .measured)
        XCTAssertTrue(ledger.add(scope: .dorm, received: w2["en8"]!.delta.received, sent: w2["en8"]!.delta.sent))

        // Total must be strictly pre-sleep (1000/400) + post-wake (300/100) = 1300/500.
        XCTAssertEqual(ledger.totals(for: .dorm).received, 1_300)
        XCTAssertEqual(ledger.totals(for: .dorm).sent, 500)
    }

    func testLedgerCeilingOverflowFailsClosedWithoutMutatingState() {
        var ledger = DailyTrafficLedger()
        let ceiling = DailyTrafficLedger.maximumTotal
        XCTAssertTrue(ledger.add(scope: .external, received: ceiling, sent: 0))
        XCTAssertTrue(ledger.add(scope: .dorm, received: 0, sent: 0))
        XCTAssertFalse(ledger.add(scope: .dorm, received: 1, sent: 0))
        XCTAssertFalse(ledger.add(scope: .external, received: 0, sent: 1))
        XCTAssertEqual(ledger.aggregate.received, ceiling)
        XCTAssertEqual(ledger.aggregate.sent, 0)
        XCTAssertEqual(ledger.totals(for: .dorm).received, 0)
    }

    func testCounterResetAndGenerationChangeResumesWithoutInventingBytes() {
        var accumulator = ScopedCounterAccumulator()
        let a = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 500_000, sent: 200_000),
            scope: .external, identity: "wired|192.168.1.5", counterGeneration: "14"
        )
        let b = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 505_000, sent: 202_000),
            scope: .external, identity: "wired|192.168.1.5", counterGeneration: "14"
        )
        let reset = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 12_000, sent: 4_000),
            scope: .external, identity: "wired|192.168.1.5", counterGeneration: "15"
        )
        let resumed = ScopedInterfaceSample(
            counters: InterfaceCounters(interfaceID: "en8", received: 13_500, sent: 4_500),
            scope: .external, identity: "wired|192.168.1.5", counterGeneration: "15"
        )

        _ = accumulator.ingest([a], day: "2026-12-02", uptime: 1)
        let db = accumulator.ingest([b], day: "2026-12-02", uptime: 2)
        XCTAssertEqual(db["en8"]?.delta.received, 5_000)

        let dr = accumulator.ingest([reset], day: "2026-12-02", uptime: 3)
        XCTAssertNotEqual(dr["en8"]?.delta.quality, .measured)
        XCTAssertEqual(dr["en8"]?.delta.received, 0)

        let dnext = accumulator.ingest([resumed], day: "2026-12-02", uptime: 4)
        XCTAssertEqual(dnext["en8"]?.delta.quality, .measured)
        XCTAssertEqual(dnext["en8"]?.delta.received, 1_500)
        XCTAssertEqual(dnext["en8"]?.delta.sent, 500)
    }

    func testMidnightFinalizationAndRestartPreservesFinalizedHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("netguard-fault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("history.sqlite")
        let store = try HistoryStore(url: dbURL)

        var ledger = DailyTrafficLedger()
        var coverage = DailyScopeCoverage()
        XCTAssertTrue(ledger.add(scope: .dorm, received: 700, sent: 300))
        coverage.observe(.init(scope: .dorm, delta: .init(received: 700, sent: 300, quality: .measured)))
        coverage.observe(.init(scope: .campusWifi, delta: .init(received: 0, sent: 0, quality: .measured)))

        let day1 = try ScopedHistoryDay.project(day: "2026-12-01", ledger: ledger, coverage: coverage)
        try store.recordScoped(day1, preserveExisting: true)

        // Simulate stale restart trying to overwrite Day 1 with lower values.
        var staleLedger = DailyTrafficLedger()
        var staleCov = DailyScopeCoverage()
        XCTAssertTrue(staleLedger.add(scope: .dorm, received: 10, sent: 5))
        staleCov.observe(.init(scope: .dorm, delta: .init(received: 10, sent: 5, quality: .measured)))
        let staleDay1 = try ScopedHistoryDay.project(day: "2026-12-01", ledger: staleLedger, coverage: staleCov)
        try store.recordScoped(staleDay1, preserveExisting: true)

        // Finalized Day 1 values must remain intact and pass backup inspection.
        let reloaded = try HistoryStore(url: dbURL)
        XCTAssertEqual(try reloaded.recent(scope: .dorm).first?.total, 1_000)
        XCTAssertEqual(try reloaded.recent(scope: .campusWifi).first?.total, 0)
        let summary = try HistoryBackupInspector.inspect(dbURL)
        XCTAssertEqual(summary.recordedDays, 1)
    }
}
