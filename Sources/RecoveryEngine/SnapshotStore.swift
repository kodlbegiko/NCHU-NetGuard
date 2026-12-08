import Foundation
import NetGuardCore

public protocol RecoverySnapshotStore: Sendable {
    func save(_ snapshot: RecoverySnapshot) async throws
    func loadPending() async throws -> RecoverySnapshot?
    func clearPending() async throws
}

/// Atomic file-backed snapshot store for crash recovery across process restarts.
public actor FileRecoverySnapshotStore: RecoverySnapshotStore {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func save(_ snapshot: RecoverySnapshot) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: [.atomic])
    }

    public func loadPending() async throws -> RecoverySnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(RecoverySnapshot.self, from: data)
        } catch {
            throw NetGuardError.snapshotCorrupted(path: fileURL.path)
        }
    }

    public func clearPending() async throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// Deterministic in-memory store for unit tests and CI.
public actor InMemoryRecoverySnapshotStore: RecoverySnapshotStore {
    private var pending: RecoverySnapshot?

    public init(initial: RecoverySnapshot? = nil) {
        self.pending = initial
    }

    public func save(_ snapshot: RecoverySnapshot) async throws {
        pending = snapshot
    }

    public func loadPending() async throws -> RecoverySnapshot? {
        pending
    }

    public func clearPending() async throws {
        pending = nil
    }
}
