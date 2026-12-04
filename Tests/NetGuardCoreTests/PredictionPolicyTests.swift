import XCTest
@testable import NetGuardCore

final class PredictionPolicyTests: XCTestCase {
    func testPersonalForecastUsesStableRatesAndRejectsShortBursts() {
        var window = ThroughputWindow()
        for second in 1...31 {
            window.ingest(identity: "fixture", uptime: Double(second), download: 4_000, upload: 1_000)
        }
        XCTAssertEqual(PredictionEngine.stableRecentRate(window.recent(at: 31)), 5_000)
        XCTAssertNil(PredictionEngine.stableRecentRate(window.recent(at: 37)))
        window.reset()
        for second in 1...60 {
            let download: Double = (20...27).contains(second) ? 8_000_000 : 0
            window.ingest(identity: "fixture", uptime: Double(second), download: download, upload: 0)
        }
        XCTAssertNil(PredictionEngine.stableRecentRate(window.recent(at: 60)))
    }

    func testPersonalMonthlyForecastUsesRecordedDaysAndIgnoresTodayAndBurst() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T09:00:00+08:00"))
        let json = """
        [
          {"day":"2026-11-27","received":100,"sent":0},
          {"day":"2026-11-30","received":110,"sent":0},
          {"day":"2026-12-01","received":90,"sent":0},
          {"day":"2026-12-02","received":8000000,"sent":0},
          {"day":"2026-12-04","received":100,"sent":0},
          {"day":"2026-12-05","received":1000,"sent":0}
        ]
        """
        let days = try JSONDecoder().decode([ProfileTrafficDay].self, from: Data(json.utf8))
        let forecast = try XCTUnwrap(MonthlyTrafficProjection.estimate(days: days, used: 8_001_190, at: date))
        XCTAssertEqual(forecast.recordedDays, 5)
        XCTAssertEqual(forecast.dailyBytes, 100)
        XCTAssertEqual(forecast.projectedBytes, 8_001_190 + 26 * 100)
        XCTAssertNil(MonthlyTrafficProjection.estimate(days: Array(days.dropFirst()), used: 8_001_190, at: date))
    }

    func testBudgetRunwayUsesTaipeiDayAndMonthBoundaries() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T15:00:00Z"))
        let result = try XCTUnwrap(BudgetRunway.estimate(used: 100, limit: 10_000,
                                                       bytesPerSecond: 1, at: date))
        XCTAssertEqual(result.projectedAtDayEnd, 3700)
        XCTAssertEqual(result.projectedAtMonthEnd, 3700)
        XCTAssertEqual(result.secondsRemaining, 9900)
        XCTAssertFalse(result.exceedsByDayEnd)
        XCTAssertFalse(result.exceedsByMonthEnd)
        XCTAssertTrue(try XCTUnwrap(BudgetRunway.estimate(used: 10_001, limit: 10_000,
                                                        bytesPerSecond: 1, at: date)).exceedsByDayEnd)
        XCTAssertNil(BudgetRunway.estimate(used: 0, limit: 10, bytesPerSecond: .infinity, at: date))
        XCTAssertNil(BudgetRunway.estimate(used: 0, limit: 10, bytesPerSecond: 0, at: date))
    }

    func testCampusReferenceQuotasAndDirectionalAlertsUseOnlyClassifiedTraffic() throws {
        let dorm = try XCTUnwrap(CampusReferenceQuota(scope: .dorm))
        let campus = try XCTUnwrap(CampusReferenceQuota(scope: .campusWifi))
        XCTAssertEqual(dorm.download, 7_000_000_000)
        XCTAssertEqual(dorm.upload, 4_000_000_000)
        XCTAssertEqual(campus.download, 10_000_000_000)
        XCTAssertEqual(campus.upload, 5_000_000_000)
        XCTAssertNil(CampusReferenceQuota(scope: .unknown))

        var traffic = DailyTrafficLedger()
        XCTAssertTrue(traffic.add(scope: .unknown, received: 9_000_000_000, sent: 6_000_000_000))
        XCTAssertTrue(traffic.add(scope: .dorm, received: 4_900_000_000, sent: 2_799_999_999))
        XCTAssertTrue(traffic.add(scope: .campusWifi, received: 6_999_999_999, sent: 4_250_000_000))
        let dormTiers = dorm.thresholdTiers(for: traffic.totals(for: .dorm))
        let campusTiers = campus.thresholdTiers(for: traffic.totals(for: .campusWifi))
        XCTAssertEqual(dormTiers.download, .warning)
        XCTAssertEqual(dormTiers.upload, .normal)
        XCTAssertEqual(campusTiers.download, .normal)
        XCTAssertEqual(campusTiers.upload, .high)

        let day = "2026-12-04"
        var download = QuotaAlertLedger()
        var upload = QuotaAlertLedger()
        XCTAssertTrue(download.shouldNotify(day: day, scope: .dorm, tier: dormTiers.download, enabled: true))
        XCTAssertTrue(traffic.add(scope: .dorm, received: 0, sent: 1))
        let next = dorm.thresholdTiers(for: traffic.totals(for: .dorm))
        XCTAssertFalse(download.shouldNotify(day: day, scope: .dorm, tier: next.download, enabled: true))
        XCTAssertTrue(upload.shouldNotify(day: day, scope: .dorm, tier: next.upload, enabled: true))
        var restored = QuotaAlertLedger()
        try restored.restore(day: day, tiers: upload.persistedTiers(day: day))
        XCTAssertFalse(restored.shouldNotify(day: day, scope: .dorm, tier: next.upload, enabled: true))
    }

    func testStableUploadCanBeLimitingBudget() throws {
        var engine = PredictionEngine()
        for _ in 0..<40 { engine.append(TrafficRateSample(seconds: 1, received: 1024, sent: 2048)) }
        let f = try XCTUnwrap(engine.forecast(receiveRemaining: 1_024_000, sendRemaining: 204_800, totalRemaining: 2_048_000))
        XCTAssertEqual(f.limitingBudget, .upload)
        XCTAssertEqual(f.earliestSeconds, 100, accuracy: 0.001)
        XCTAssertEqual(f.latestSeconds, 100, accuracy: 0.001)
    }
    func testSparseIdleAndResetDoNotPredict() {
        var engine = PredictionEngine()
        for _ in 0..<29 { engine.append(TrafficRateSample(seconds: 1, received: 1024, sent: 0)) }
        XCTAssertNil(engine.forecast(receiveRemaining: 10000, sendRemaining: 10000, totalRemaining: 10000))
        engine.append(TrafficRateSample(seconds: 10, received: 1024, sent: 0))
        for _ in 0..<40 { engine.append(TrafficRateSample(seconds: 1, received: 0, sent: 0)) }
        XCTAssertNil(engine.forecast(receiveRemaining: 10000, sendRemaining: 10000, totalRemaining: 10000))
    }
    func testVariableRatesDeclineToPredict() {
        var engine = PredictionEngine()
        for i in 0..<40 {
            engine.append(TrafficRateSample(seconds: 1, received: i % 2 == 0 ? 1024 : 100_000, sent: 0))
        }
        XCTAssertNil(engine.forecast(receiveRemaining: 1000000, sendRemaining: 1000000, totalRemaining: 2000000))
    }
    func testDurationWeightingDoesNotExtrapolateShortSpikes() {
        var engine = PredictionEngine()
        for _ in 0..<20 { engine.append(.init(seconds: 5, received: 0, sent: 0)) }
        for _ in 0..<60 { engine.append(.init(seconds: 0.25, received: 100_000, sent: 0)) }
        XCTAssertNil(engine.forecast(receiveRemaining: 1_000_000, sendRemaining: 1_000_000, totalRemaining: 2_000_000))
    }
    func testRateRegimeShiftSuppressesForecast() {
        var engine = PredictionEngine()
        for _ in 0..<30 { engine.append(.init(seconds: 1, received: 1024, sent: 0)) }
        for _ in 0..<30 { engine.append(.init(seconds: 1, received: 3072, sent: 0)) }
        XCTAssertNil(engine.forecast(receiveRemaining: 1_000_000, sendRemaining: 1_000_000, totalRemaining: 2_000_000))
    }
    func testExhaustedBudgetDoesNotRequireRate() {
        let engine = PredictionEngine()
        let result = engine.forecast(receiveRemaining: 100, sendRemaining: 0, totalRemaining: 100)
        XCTAssertEqual(result?.limitingBudget, .upload)
        XCTAssertEqual(result?.latestSeconds, 0)
    }
    func testWalkForwardBacktestSeparatesResolvedAndCensored() throws {
        let samples = Array(repeating: TrafficRateSample(seconds: 1, received: 1024, sent: 2048), count: 100)
        let result = try XCTUnwrap(QuotaBacktest.evaluate(samples: samples, receiveBudget: 1_000_000,
            sendBudget: 20_480, totalBudget: 2_000_000))
        XCTAssertEqual(result.origins, 3)
        XCTAssertEqual(result.predicted, 3)
        XCTAssertEqual(result.resolved, 3)
        XCTAssertEqual(result.consistent, 3)
        XCTAssertEqual(result.intervalConsistency, 1)
        let censored = try XCTUnwrap(QuotaBacktest.evaluate(samples: samples, receiveBudget: 1_000_000,
            sendBudget: 40_960, totalBudget: 2_000_000))
        XCTAssertEqual(censored.resolved, 2)
        XCTAssertEqual(censored.censored, 1)
        XCTAssertNil(QuotaBacktest.evaluate(samples: samples + [.init(seconds: .nan, received: 0, sent: 0)],
            receiveBudget: 1_000_000, sendBudget: 40_960, totalBudget: 2_000_000))
    }
    func testLocalForecastExplicitlyLabelsGapsAndNeverClaimsBilling() throws {
        let assessment = try XCTUnwrap(LocalQuotaPolicy.assess(received: 80, sent: 10,
            receiveLimit: 100, sendLimit: 100, totalLimit: 200))
        let result = LocalForecastPresentation.describe(assessment: assessment,
            forecast: .init(earliestSeconds: 30, latestSeconds: 50, limitingBudget: .download), hasGaps: true)
        XCTAssertTrue(result.message.contains("不到 1 分鐘"))
        XCTAssertTrue(result.message.contains("未觀測流量不計入"))
        XCTAssertTrue(result.message.contains("非校方結算"))
        let unavailable = LocalForecastPresentation.describe(assessment: assessment,
            forecast: nil, hasGaps: true)
        XCTAssertTrue(unavailable.message.contains("暫無可靠速率推估"))
        XCTAssertTrue(unavailable.message.contains("未觀測流量不計入"))
        XCTAssertEqual(LocalForecastPresentation.describe(assessment: nil, forecast: nil, hasGaps: true).level, "unknown")
        XCTAssertTrue(LocalForecastPresentation.describe(assessment: assessment,
            forecast: .init(earliestSeconds: 0, latestSeconds: 0, limitingBudget: .upload), hasGaps: false).message.contains("達設定上限"))
        XCTAssertTrue(LocalForecastPresentation.describe(assessment: assessment,
            forecast: .init(earliestSeconds: .nan, latestSeconds: 10, limitingBudget: .download), hasGaps: false).message.contains("暫無可靠速率推估"))
    }
    func testForecastSeparatesUnobservedAndUnattributedTraffic() throws {
        let assessment = try XCTUnwrap(LocalQuotaPolicy.assess(received: 80, sent: 10,
            receiveLimit: 100, sendLimit: 100, totalLimit: 200))
        let forecast = QuotaForecast(earliestSeconds: 30, latestSeconds: 50, limitingBudget: .download)
        let unattributed = LocalForecastPresentation.describe(assessment: assessment,
            forecast: forecast, hasGaps: false, hasUnattributedTraffic: true)
        XCTAssertTrue(unattributed.message.contains("未歸類流量不計入"))
        XCTAssertFalse(unattributed.message.contains("未觀測流量不計入"))
        let both = LocalForecastPresentation.describe(assessment: assessment,
            forecast: nil, hasGaps: true, hasUnattributedTraffic: true)
        XCTAssertTrue(both.message.contains("未歸類流量不計入"))
        XCTAssertTrue(both.message.contains("未觀測流量不計入"))
        let normal = LocalForecastPresentation.describe(assessment: assessment,
            forecast: forecast, hasGaps: false)
        XCTAssertFalse(normal.message.contains("不計入"))
    }
    func testPolicyConsidersUploadAndTotal() throws {
        let assessment = try XCTUnwrap(LocalQuotaPolicy.assess(received: 0, sent: 380, receiveLimit: 700, sendLimit: 400, totalLimit: 1100))
        XCTAssertEqual(assessment.tier, .critical)
        XCTAssertEqual(assessment.limitingBudget, .upload)
        XCTAssertNil(LocalQuotaPolicy.assess(received: 0, sent: 0, receiveLimit: 0, sendLimit: 400, totalLimit: 1100))
    }
    func testLedgerDoesNotReopenOnClockRollbackOrDisabledFutureDay() {
        var ledger = QuotaAlertLedger()
        let today = "2026-11-28"
        XCTAssertTrue(ledger.shouldNotify(day: today, scope: .dorm, tier: .warning, enabled: true))
        XCTAssertFalse(ledger.shouldNotify(day: "2026-11-27", scope: .dorm, tier: .critical, enabled: true))
        XCTAssertFalse(ledger.shouldNotify(day: "2026-11-29", scope: .dorm, tier: .critical, enabled: false))
        XCTAssertFalse(ledger.shouldNotify(day: "2026-11-29", scope: .unknown, tier: .critical, enabled: true))
        XCTAssertFalse(ledger.shouldNotify(day: today, scope: .dorm, tier: .warning, enabled: true))
        XCTAssertTrue(ledger.shouldNotify(day: today, scope: .dorm, tier: .high, enabled: true))
    }
    func testLedgerIsPerScopeAndDay() {
        var ledger = QuotaAlertLedger()
        XCTAssertTrue(ledger.shouldNotify(day: "a", scope: .dorm, tier: .warning, enabled: true))
        XCTAssertFalse(ledger.shouldNotify(day: "a", scope: .dorm, tier: .warning, enabled: true))
        XCTAssertFalse(ledger.shouldNotify(day: "a", scope: .dorm, tier: .high, enabled: false))
        XCTAssertTrue(ledger.shouldNotify(day: "a", scope: .dorm, tier: .high, enabled: true))
        XCTAssertTrue(ledger.shouldNotify(day: "a", scope: .campusWifi, tier: .warning, enabled: true))
        XCTAssertTrue(ledger.shouldNotify(day: "b", scope: .dorm, tier: .warning, enabled: true))
    }
}
