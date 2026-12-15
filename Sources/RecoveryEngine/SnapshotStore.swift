import Foundation
import NetGuardCore

public protocol RecoverySnapshotStore: Sendable {
    func save(_ snapshot: RecoverySnapshot) async throws
    func loadPending() async throws -> RecoverySnapshot?
    func clearPending() async throws
}

public enum SnapshotQuarantineResult: Sendable, Equatable {
    case missing
    case quarantined(backupPath: String?)
    case failed(String)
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
        // Use POSIX lstat to distinguish ENOENT (truly absent) from EACCES/EPERM (inaccessible directory)
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT { return nil }
            let errStr = String(cString: strerror(err))
            throw NetGuardError.snapshotCorrupted(path: "\(fileURL.path): \(errStr) (errno=\(err))")
        }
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
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT { return }
            let errStr = String(cString: strerror(err))
            throw NetGuardError.snapshotCorrupted(path: "\(fileURL.path): \(errStr) (errno=\(err))")
        }
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Safely quarantines (moves aside) or removes a corrupted snapshot file.
    /// Uses `lstat` so permission-denied (`EACCES`/`EPERM`) returns `.failed` instead of `.missing`.
    public func quarantineCorruptedFile(timestamp: Int = Int(Date().timeIntervalSince1970)) async -> SnapshotQuarantineResult {
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            let errStr = String(cString: strerror(err))
            return .failed("cannot inspect snapshot (\(errStr), errno=\(err))")
        }
        let backupURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(fileURL.deletingPathExtension().lastPathComponent).corrupted-\(timestamp).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
            return .quarantined(backupPath: backupURL.path)
        } catch let moveError {
            do {
                try FileManager.default.removeItem(at: fileURL)
                return .quarantined(backupPath: nil)
            } catch let removeError {
                return .failed("move failed (\(moveError.localizedDescription)); remove failed (\(removeError.localizedDescription))")
            }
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
