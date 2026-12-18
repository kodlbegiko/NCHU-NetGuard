import Foundation
import NetGuardCore
import TrafficEngine
import XCTest

final class LiveRateTrendTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_798_720_000)
    private let idle = LiveTransferRate(rxBytesPerSecond: 0, txBytesPerSecond: 0)

    func testColdStartAndFailedReadsAreNotMeasuredZero() {
        let tracker = InterfaceCounterTracker()
        XCTAssertNil(tracker.liveRates().physical)
        tracker.ingest([sample(time: 1, bytes: 100)])
        XCTAssertNil(tracker.liveRates().physical)
        tracker.ingest([sample(time: 3, bytes: 100)])
        XCTAssertEqual(tracker.liveRates().physical, idle)
        tracker.ingest([], at: date.addingTimeInterval(5))
        XCTAssertNil(tracker.liveRates().physical)
        XCTAssertTrue(tracker.liveRates().byInterface.isEmpty)
        tracker.ingest([sample(time: 7, bytes: 140)])
        XCTAssertNil(tracker.liveRates().physical)
        XCTAssertEqual(tracker.physicalTotals().rxBytes, 40)
        tracker.ingest([sample(time: 9, bytes: 150)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 5)
    }

    func testGapResetAndWakeInvalidateOnlyCurrentRate() {
        let tracker = InterfaceCounterTracker()
        tracker.ingest([sample(time: 1, bytes: 100)])
        tracker.ingest([sample(time: 51, bytes: 600)])
        XCTAssertNil(tracker.liveRates().physical)
        XCTAssertEqual(tracker.physicalTotals().rxBytes, 500)
        tracker.ingest([sample(time: 53, bytes: 620)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 10)
        XCTAssertEqual(tracker.summaries()["en0"]?.freshness, .stale)
        tracker.ingest([sample(time: 55, bytes: 1)])
        XCTAssertNil(tracker.liveRates().physical)
        tracker.ingest([sample(time: 57, bytes: 21)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 10)
        tracker.invalidateLiveRateContinuity()
        XCTAssertNil(tracker.liveRates().physical)
        tracker.ingest([sample(time: 59, bytes: 41)])
        XCTAssertNil(tracker.liveRates().physical)
        tracker.ingest([sample(time: 61, bytes: 61)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 10)
        XCTAssertEqual(tracker.physicalTotals().rxBytes, 580)
    }

    func testNewPhysicalInterfacePreventsPartialAggregateAndVPNIsNotAdded() {
        let tracker = InterfaceCounterTracker()
        tracker.ingest([sample(time: 1, bytes: 100), sample("utun1", time: 1, bytes: 100)])
        tracker.ingest([sample(time: 3, bytes: 120), sample("en5", time: 3, bytes: 300),
                        sample("utun1", time: 3, bytes: 200)])
        XCTAssertNil(tracker.liveRates().physical)
        XCTAssertEqual(tracker.liveRates().byInterface["en0"]?.rxBytesPerSecond, 10)
        XCTAssertNil(tracker.liveRates().byInterface["en5"])
        tracker.ingest([sample(time: 5, bytes: 140), sample("en5", time: 5, bytes: 310),
                        sample("utun1", time: 5, bytes: 300)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 15)
        tracker.ingest([sample("en5", time: 7, bytes: 320), sample("utun1", time: 7, bytes: 400)])
        XCTAssertEqual(tracker.liveRates().physical?.rxBytesPerSecond, 5)
        XCTAssertNil(tracker.liveRates().byInterface["en0"])
        tracker.ingest([sample("utun1", time: 9, bytes: 500)])
        XCTAssertNil(tracker.liveRates().physical)
    }

    func testTrendUsesElapsedTimeKeepsMeasuredZeroAndBreaksAtMissingOrLateTick() {
        var trend = LiveRateTrend()
        trend.record(idle, uptime: 100)
        trend.record(nil, uptime: 102)
        trend.record(idle, uptime: 107)
        XCTAssertEqual(trend.recordedPoints.map(\.secondsFromLatest), [-7, 0])
        XCTAssertEqual(trend.recordedPoints.map(\.rate), [idle, idle])
        XCTAssertNotEqual(trend.recordedPoints[0].segment, trend.recordedPoints[1].segment)
        XCTAssertEqual(trend.recentRates(limit: 3), [idle, nil, idle])
        trend.record(idle, uptime: 159)
        XCTAssertEqual(trend.recordedPoints.map(\.secondsFromLatest), [-59, -52, 0])
        XCTAssertNotEqual(trend.recordedPoints[1].segment, trend.recordedPoints[2].segment)
        trend.record(nil, uptime: 161)
        XCTAssertNil(trend.latestRate)
        XCTAssertEqual(trend.recordedPoints.map(\.secondsFromLatest), [-54, -2])
    }

    private func sample(_ name: String = "en0", time: Double, bytes: UInt64) -> RawInterfaceSample {
        .init(interfaceName: name, rawRxBytes: bytes, rawTxBytes: 50,
              capturedAt: date.addingTimeInterval(time), monotonicSeconds: time)
    }
}
