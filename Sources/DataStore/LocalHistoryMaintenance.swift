import Observation

public enum LocalHistoryMaintenanceError: Error, Equatable {
    case pendingWrites
}

/// Coordinates explicit local history actions with writers on the app's main actor.
/// An erase blocks new writers, drains already-admitted writes, and only resets the
/// caller's in-memory state after its database transaction commits.
@MainActor
@Observable
public final class LocalHistoryMaintenance {
    public enum Operation: Equatable, Sendable {
        case importLegacy
        case pruneHistory
        case eraseHistory
    }

    public private(set) var activeOperation: Operation?
    @ObservationIgnored private var writers = 0
    private let maxDrainWait: Duration

    public init(maxDrainWait: Duration = .seconds(2)) {
        self.maxDrainWait = maxDrainWait
    }

    public func beginWrite() -> Bool {
        guard activeOperation != .eraseHistory else { return false }
        writers += 1
        return true
    }

    public func endWrite() {
        precondition(writers > 0, "Ending a write without admission")
        writers -= 1
    }

    /// Returns false when another explicit maintenance action is already running.
    @discardableResult
    public func perform(
        _ operation: Operation,
        work: @MainActor () async throws -> Void,
        committed: @MainActor () -> Void = {}
    ) async throws -> Bool {
        guard activeOperation == nil else { return false }
        activeOperation = operation
        defer { activeOperation = nil }

        if operation == .eraseHistory {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: maxDrainWait)
            while writers > 0 {
                guard clock.now < deadline else { throw LocalHistoryMaintenanceError.pendingWrites }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        try Task.checkCancellation()
        try await work()
        committed()
        return true
    }
}
