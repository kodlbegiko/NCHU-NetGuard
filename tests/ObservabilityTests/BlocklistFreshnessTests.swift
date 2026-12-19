import Foundation
import NCHUCampusProvider
import NetGuardCore
import XCTest

final class BlocklistFreshnessTests: XCTestCase {
    private let fetchedAt = Date(timeIntervalSince1970: 1_796_716_800)

    func testListedAndNotListedResultsBothExpire() {
        for isBlocked in [true, false] {
            let result = NCHUBlockStatus(isBlocked: isBlocked, reason: nil, observedAt: fetchedAt, freshness: .fresh)
            XCTAssertEqual(result.assessed(at: fetchedAt.addingTimeInterval(300), maxAgeSeconds: 300), result)
            let aged = result.assessed(at: fetchedAt.addingTimeInterval(301), maxAgeSeconds: 300)
            XCTAssertEqual(aged.freshness, .stale)
            XCTAssertEqual(aged.observedAt, fetchedAt)
        }
    }

    func testFutureTimestampIsNotAnActiveBlocklistResult() {
        let result = NCHUBlockStatus(isBlocked: true, reason: "example", observedAt: fetchedAt, freshness: .fresh)
        let aged = result.assessed(at: fetchedAt.addingTimeInterval(-1), maxAgeSeconds: 300)
        XCTAssertEqual(aged.freshness, .unknown)
        XCTAssertFalse(aged.isBlocked)
        XCTAssertNil(aged.reason)
    }

    func testUnknownAndStaleEvidenceCannotBecomeFreshAgain() {
        for freshness in [DataFreshness.unknown, .stale] {
            let result = NCHUBlockStatus(isBlocked: false, reason: nil, observedAt: fetchedAt, freshness: freshness)
            XCTAssertEqual(result.assessed(at: fetchedAt, maxAgeSeconds: 300), result)
        }
    }
}
