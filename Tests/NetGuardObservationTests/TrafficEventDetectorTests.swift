import Foundation
import XCTest
import NetGuardObservation

final class TrafficEventDetectorTests: XCTestCase {
    private func sample(_ detector: inout TrafficEventDetector, _ time: Double,
                        rate: Double, identity: String = "a") {
        detector.ingest(identity: identity, uptime: time,
            date: Date(timeIntervalSince1970: 1_800_000_000 + time), download: rate, upload: 0)
    }
    func testSurgeRequiresPriorBaselineAndDoesNotRepeatDuringEpisode() {
        var detector = TrafficEventDetector()
        for time in 0..<20 { sample(&detector, Double(time), rate: 100_000) }
        sample(&detector, 20, rate: 2_000_000)
        sample(&detector, 21, rate: 2_000_000)
        XCTAssertEqual(detector.recent().map(\.kind), [.surge])
        XCTAssertEqual(detector.recent().first?.referenceBytesPerSecond, 100_000)
    }
    func testSubthresholdTrafficRearmsSurgeAndKeepsLatestEvent() {
        var detector = TrafficEventDetector()
        for time in 0..<20 { sample(&detector, Double(time), rate: 100_000) }
        XCTAssertNil(detector.latestEvent)
        sample(&detector, 20, rate: 2_000_000)
        let original = detector.latestEvent?.id
        XCTAssertNotNil(original)
        for time in 21..<80 { sample(&detector, Double(time), rate: 100_000) }
        XCTAssertEqual(detector.latestEvent?.id, original)
        sample(&detector, 80, rate: 2_000_000)
        XCTAssertEqual(detector.recent().map(\.kind), [.surge, .surge])
        XCTAssertNotEqual(detector.latestEvent?.id, original)
        XCTAssertEqual(detector.latestEvent, detector.recent().first)
    }
    func testSustainedHighRequiresContinuousDurationAndRearms() {
        var detector = TrafficEventDetector()
        for time in 0...9 { sample(&detector, Double(time), rate: 6_000_000) }
        XCTAssertTrue(detector.recent().isEmpty)
        sample(&detector, 10, rate: 6_000_000)
        sample(&detector, 11, rate: 6_000_000)
        XCTAssertEqual(detector.recent().map(\.kind), [.sustainedHigh])
        sample(&detector, 12, rate: 0)
        for time in 13...23 { sample(&detector, Double(time), rate: 6_000_000) }
        XCTAssertEqual(detector.recent().filter { $0.kind == .sustainedHigh }.count, 2)
    }
    func testGapAndIdentityChangeNeverBridgeHighEpisode() {
        var detector = TrafficEventDetector()
        for time in 0...8 { sample(&detector, Double(time), rate: 6_000_000) }
        detector.ingest(identity: nil, uptime: 9, date: Date(), download: nil, upload: nil)
        detector.ingest(identity: nil, uptime: 10, date: Date(), download: nil, upload: nil)
        sample(&detector, 11, rate: 6_000_000)
        sample(&detector, 12, rate: 6_000_000, identity: "b")
        sample(&detector, 19, rate: 6_000_000, identity: "b")
        XCTAssertEqual(detector.recent().map(\.kind), [.observationGap, .observationGap])
        detector.resetContinuity()
        sample(&detector, 30, rate: 6_000_000)
        XCTAssertEqual(detector.recent().count, 2)
    }
    func testBoundedHistoryAndClear() {
        var detector = TrafficEventDetector()
        for time in 0..<150 {
            sample(&detector, Double(time * 2), rate: 0)
            detector.ingest(identity: nil, uptime: Double(time * 2 + 1), date: Date(), download: nil, upload: nil)
        }
        XCTAssertEqual(detector.recent().count, 100)
        XCTAssertEqual(Set(detector.recent().map(\.id)).count, 100)
        detector.clear()
        XCTAssertTrue(detector.recent().isEmpty)
    }

    func testRuleValidationAndRoundTrip() throws {
        XCTAssertNil(TrafficEventRules(highMiB: 0, highSeconds: 10, surgeMiB: 1, surgeMultiplier: 4))
        XCTAssertNil(TrafficEventRules(highMiB: 5, highSeconds: 121, surgeMiB: 1, surgeMultiplier: 4))
        XCTAssertNil(TrafficEventRules(highMiB: 5, highSeconds: 10, surgeMiB: 1, surgeMultiplier: 1))
        let rules = try XCTUnwrap(TrafficEventRules(highMiB: 2, highSeconds: 5, surgeMiB: 3, surgeMultiplier: 6))
        XCTAssertEqual(TrafficEventRules.validatedDecode(try JSONEncoder().encode(rules)), rules)
        XCTAssertNil(TrafficEventRules.validatedDecode(Data(#"{"highMiB":0,"highSeconds":10,"surgeMiB":1,"surgeMultiplier":4}"#.utf8)))
        XCTAssertNil(TrafficEventRules.validatedDecode(Data(repeating: 32, count: 4097)))
    }

    func testRuleChangesResetContinuityWithoutErasingEvents() throws {
        var detector = TrafficEventDetector()
        for time in 0...10 { sample(&detector, Double(time), rate: 6_000_000) }
        XCTAssertEqual(detector.recent().count, 1)
        let rules = try XCTUnwrap(TrafficEventRules(highMiB: 2, highSeconds: 5, surgeMiB: 1, surgeMultiplier: 4))
        detector.configure(rules)
        for time in 11...15 { sample(&detector, Double(time), rate: 3_000_000) }
        XCTAssertEqual(detector.recent().count, 1)
        sample(&detector, 16, rate: 3_000_000)
        XCTAssertEqual(detector.recent().count, 2)
        XCTAssertEqual(detector.recent().first?.duration, 5)
    }

    func testConfiguredSurgeRequiresAbsoluteAndRelativeThresholds() throws {
        var detector = TrafficEventDetector()
        detector.configure(try XCTUnwrap(TrafficEventRules(highMiB: 20, highSeconds: 10, surgeMiB: 2, surgeMultiplier: 6)))
        for time in 0..<20 { sample(&detector, Double(time), rate: 500_000) }
        sample(&detector, 20, rate: 2_500_000)
        XCTAssertTrue(detector.recent().isEmpty)
        sample(&detector, 21, rate: 3_100_000)
        XCTAssertEqual(detector.recent().map(\.kind), [.surge])
    }


    func testEventNotificationCooldownAndDeduplication() throws {
        var detector = TrafficEventDetector()
        for t in 0...10 {
            detector.ingest(identity: "test", uptime: Double(t), date: Date(), download: 6_000_000, upload: 0)
        }
        let first = try XCTUnwrap(detector.recent().first)
        var gate = TrafficEventNotificationGate()
        XCTAssertFalse(gate.reserve(first, uptime: .nan))
        XCTAssertTrue(gate.reserve(first, uptime: 10))
        XCTAssertFalse(gate.reserve(first, uptime: 130))
        detector.resetContinuity()
        for t in 20...30 {
            detector.ingest(identity: "test", uptime: Double(t), date: Date(), download: 6_000_000, upload: 0)
        }
        let second = try XCTUnwrap(detector.recent().first)
        XCTAssertFalse(gate.reserve(second, uptime: 129))
        XCTAssertTrue(gate.reserve(second, uptime: 130))
        detector.ingest(identity: nil, uptime: 31, date: Date(), download: nil, upload: nil)
        let gap = try XCTUnwrap(detector.recent().first)
        XCTAssertEqual(gap.kind, .observationGap)
        XCTAssertFalse(gate.reserve(gap, uptime: 250))
    }

}
