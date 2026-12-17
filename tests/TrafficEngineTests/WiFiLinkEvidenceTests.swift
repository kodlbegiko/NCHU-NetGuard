import NetGuardCore
@testable import TrafficEngine
import XCTest

final class WiFiLinkEvidenceTests: XCTestCase {
    func testOnlyMatchingIdentityCanRenewAndExpiresWithoutEvidence() {
        var proof = WiFiLinkEvidence()
        XCTAssertTrue(proof.bind(before: "access-a", after: "access-a", at: 10))
        XCTAssertTrue(proof.renew(matching: "access-a", at: 22, maxAge: 20))
        XCTAssertFalse(proof.renew(matching: "access-b", at: 23, maxAge: 20))
        XCTAssertFalse(proof.renew(matching: nil, at: 23, maxAge: 20))
        XCTAssertFalse(proof.isCurrent(at: 43, maxAge: 20))
        XCTAssertFalse(proof.renew(matching: "access-a", at: 44, maxAge: 20))
    }

    func testUnavailableAndChangedEvidenceCannotCertifyAnInterval() {
        var proof = WiFiLinkEvidence()
        XCTAssertTrue(proof.bind(before: "access-a", after: "access-a", at: 10))
        XCTAssertFalse(proof.bind(before: "access-a", after: "access-b", at: 12))
        XCTAssertFalse(proof.isCurrent(at: 12, maxAge: 20))
        XCTAssertFalse(proof.bind(before: nil, after: nil, at: 13))
        XCTAssertFalse(proof.isCurrent(at: 13, maxAge: 20))
    }

    func testSecondaryWiFiEventKeepsWiredIntervalAndInvalidatesLateResult() {
        var attribution = InterfaceScopeAttribution()
        let token = attribution.beginProbe()
        XCTAssertTrue(attribution.publish(["en0": .campusWifi, "en5": .dormWired], for: token))
        _ = attribution.stableInterfaces(in: ["en0", "en5"])
        attribution.invalidate(interface: "en0")
        XCTAssertFalse(attribution.publish(["en0": .campusWifi], for: token))
        XCTAssertEqual(attribution.scope(for: "en0"), .unclassified)
        XCTAssertEqual(attribution.scope(for: "en5"), .dormWired)
        XCTAssertEqual(attribution.stableInterfaces(in: ["en0", "en5"]), ["en5"])
    }
}
