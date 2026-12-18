import Foundation
import NetGuardCore
import XCTest

final class NativeBuildIdentityTests: XCTestCase {
    func testRetainsReleaseVersionAndReportsTheFullDirtyBaseRevision() throws {
        let revision = String(repeating: "a9", count: 20)
        let identity = NativeBuildIdentity(info: [
            "CFBundleShortVersionString": "4.5.0",
            "CFBundleVersion": "450",
            "NetGuardBuildRevision": revision,
            "NetGuardBuildSourceState": "modified"
        ])
        XCTAssertEqual(identity.version, "4.5.0")
        XCTAssertEqual(identity.bundleBuild, "450")
        XCTAssertEqual(identity.gitCommit, revision)
        XCTAssertEqual(identity.sourceState, .modified)
        let payload = try JSONEncoder().encode(identity)
        XCTAssertEqual(try JSONDecoder().decode(NativeBuildIdentity.self, from: payload), identity)
    }

    func testUnmarkedOrInvalidMetadataNeverPretendsToBeACleanCommit() {
        let unmarked = NativeBuildIdentity(info: ["CFBundleVersion": "450"])
        XCTAssertNil(unmarked.gitCommit)
        XCTAssertEqual(unmarked.sourceState, .unknown)
        let invalid = NativeBuildIdentity(info: [
            "NetGuardBuildRevision": "wrong",
            "NetGuardBuildSourceState": "clean"
        ])
        XCTAssertNil(invalid.gitCommit)
        XCTAssertEqual(invalid.sourceState, .unknown)
    }
}
