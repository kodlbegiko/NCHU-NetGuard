import DataStore
import Foundation
import XCTest

final class LocalInstanceLeaseTests: XCTestCase {
    func testExistingFileIsNotRemovedOrTruncatedAndLeaseEndsWhenReleased() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let lockFile = LocalInstanceLease.fileURL(in: home)
        let original = Data("fixture".utf8)
        try original.write(to: lockFile)

        var first: LocalInstanceLease? = try LocalInstanceLease(fileURL: lockFile)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try LocalInstanceLease(fileURL: lockFile)) { error in
            XCTAssertEqual(error as? LocalInstanceLeaseError, .alreadyRunning)
        }
        first = nil
        XCTAssertEqual(try Data(contentsOf: lockFile), original)
        let second = try LocalInstanceLease(fileURL: lockFile)
        withExtendedLifetime(second) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: lockFile.path))
        }
    }

    func testRefusesNonRegularAndRedirectedLockPaths() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let lockFile = LocalInstanceLease.fileURL(in: home)
        try FileManager.default.createDirectory(at: lockFile, withIntermediateDirectories: false)
        XCTAssertThrowsError(try LocalInstanceLease(fileURL: lockFile))
        try FileManager.default.removeItem(at: lockFile)

        let target = home.appendingPathComponent("test-file.txt")
        let original = Data("private fixture".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: lockFile, withDestinationURL: target)
        XCTAssertThrowsError(try LocalInstanceLease(fileURL: lockFile))
        XCTAssertEqual(try Data(contentsOf: target), original)
    }
}
