import Foundation
import NetGuardCore
import PredictionEngine
import TrafficEngine
import XCTest

final class ForecastEvidenceTests: XCTestCase {
    private let anchor = Date(timeIntervalSince1970: 1_798_750_000)

    func testMissingOrSparseEvidenceIsNotAQuietAssessment() {
        let baseline = (0..<6).map { offset in
            ThroughputSample(timestamp: anchor.addingTimeInterval(Double(offset)), bytesPerSecond: 0)
        }
        XCTAssertEqual(TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: nil, baselineSamples: baseline).assessment,
                       .insufficientData)
        XCTAssertEqual(TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: 0, baselineSamples: []).assessment,
                       .insufficientData)
        XCTAssertEqual(TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: 0, baselineSamples: baseline).assessment,
                       .noSpike)
        XCTAssertEqual(TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: 600_000, baselineSamples: baseline).assessment,
                       .spike)
    }

    func testOlderAnomalyJSONDoesNotTreatFalseAsEvidenceOfQuiet() throws {
        let old = Data(#"{"isAnomaly":false,"reason":"Insufficient baseline samples"}"#.utf8)
        let decoded = try JSONDecoder().decode(AnomalyReport.self, from: old)
        XCTAssertEqual(decoded.assessment, .insufficientData)
        let newer = TrafficPredictor.detectSpikeAnomaly(
            currentBytesPerSecond: 0, baselineSamples: (0..<5).map { i in
                ThroughputSample(timestamp: anchor.addingTimeInterval(Double(i)), bytesPerSecond: 0)
            }
        )
        let roundTrip = try JSONDecoder().decode(AnomalyReport.self, from: JSONEncoder().encode(newer))
        XCTAssertEqual(roundTrip.assessment, .noSpike)
    }

    func testForecastCannotContinueAfterTodaysLedgerEnds() {
        let baseline = (0..<12).map { offset in
            ThroughputSample(timestamp: anchor.addingTimeInterval(Double(offset)), bytesPerSecond: 1_000_000)
        }
        let within = TrafficPredictor.forecastTimeToQuota(
            remainingBytes: 30_000_000, samples: baseline, secondsUntilLocalDayEnds: 60
        )
        XCTAssertNil(within.limit)
        XCTAssertEqual(within.estimatedSecondsToQuota, 30)
        for remaining in [UInt64(60_000_000), 600_000_000] {
            let beyond = TrafficPredictor.forecastTimeToQuota(
                remainingBytes: remaining, samples: baseline, secondsUntilLocalDayEnds: 60
            )
            XCTAssertEqual(beyond.limit, .localDayEndsFirst)
            XCTAssertNil(beyond.estimatedSecondsToQuota)
        }
        let alreadyReached = TrafficPredictor.forecastTimeToQuota(
            remainingBytes: 0, samples: [], secondsUntilLocalDayEnds: 60
        )
        XCTAssertEqual(alreadyReached.estimatedSecondsToQuota, 0)
        XCTAssertNil(alreadyReached.limit)
    }

    func testForecastHorizonUsesTheLedgerCalendarAcrossDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tracker = InterfaceCounterTracker(calendar: calendar)
        let spring = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let fall = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        let late = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23, minute: 59)))
        XCTAssertEqual(tracker.secondsUntilLocalDayEnds(after: spring), 23 * 3_600)
        XCTAssertEqual(tracker.secondsUntilLocalDayEnds(after: fall), 25 * 3_600)
        XCTAssertEqual(tracker.secondsUntilLocalDayEnds(after: late), 60)
    }

    func testMeasurementHistoryDropsPlaybackAcrossGapsAndKeepsRealZero() {
        var history = MeasuredThroughputHistory()
        history.record(5, at: anchor)
        history.record(0, at: anchor.addingTimeInterval(2))
        XCTAssertEqual(history.samples.map(\.bytesPerSecond), [5, 0])
        history.record(nil, at: anchor.addingTimeInterval(4))
        XCTAssertTrue(history.samples.isEmpty)
        history.record(3, at: anchor.addingTimeInterval(6))
        history.record(7, at: anchor.addingTimeInterval(50))
        XCTAssertEqual(history.samples.map(\.bytesPerSecond), [7])
        history.record(8, at: anchor.addingTimeInterval(40))
        XCTAssertEqual(history.samples.map(\.bytesPerSecond), [8])
    }

    func testScopeMeasurementDoesNotTreatPartialOrUnstableSamplesAsIdle() {
        var attribution = InterfaceScopeAttribution()
        let generation = attribution.beginProbe()
        XCTAssertTrue(attribution.publish(["en0": .dormWired, "en5": .dormWired, "utun1": .dormWired], for: generation))
        let sampled: Set<String> = ["en0", "en5", "utun1"]
        let rx = LiveTransferRate(rxBytesPerSecond: 30, txBytesPerSecond: 90)
        let idle = LiveTransferRate(rxBytesPerSecond: 0, txBytesPerSecond: 0)
        XCTAssertNil(attribution.measuredDownloadRate(for: .dormWired, sampledInterfaces: sampled, stableInterfaces: sampled,
                                                      byInterface: ["en0": idle, "utun1": rx]))
        XCTAssertNil(attribution.measuredDownloadRate(for: .dormWired, sampledInterfaces: sampled, stableInterfaces: ["en5"],
                                                      byInterface: ["en0": idle, "en5": rx]))
        XCTAssertEqual(attribution.measuredDownloadRate(for: .dormWired, sampledInterfaces: sampled, stableInterfaces: sampled,
                                                        byInterface: ["en0": idle, "en5": rx, "utun1": rx]), 30)
        XCTAssertEqual(attribution.measuredDownloadRate(for: .dormWired, sampledInterfaces: sampled, stableInterfaces: sampled,
                                                        byInterface: ["en0": idle, "en5": idle]), 0)
    }
}
