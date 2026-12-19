/// Checkpoint timing takes monotonically increasing uptime, never the date used to own ledger rows.
public struct LedgerCheckpointSchedule: Sendable {
    public enum Outcome: Sendable, Equatable {
        case saved
        case morePending
        case failed
        case deferred
    }

    private static let regularInterval = 60.0
    private static let delays = [5.0, 10.0, 20.0, 40.0, 60.0]
    public private(set) var isInFlight = false
    private var lastCompletion: Double?
    private var nextAttempt: Double?
    private var failures = 0

    public init() {}

    public func isDue(at uptime: Double) -> Bool {
        guard uptime.isFinite, !isInFlight else { return false }
        guard let lastCompletion, let nextAttempt else { return true }
        return uptime < lastCompletion || uptime >= nextAttempt
    }

    /// Immediate user refreshes, date rollovers and final saves still share the same in-flight gate.
    public mutating func begin(at uptime: Double, immediate: Bool = false) -> Bool {
        guard uptime.isFinite, !isInFlight, immediate || isDue(at: uptime) else { return false }
        isInFlight = true
        return true
    }

    public mutating func finish(at uptime: Double, outcome: Outcome) {
        guard isInFlight else { return }
        isInFlight = false
        let delay: Double
        switch outcome {
        case .saved:
            failures = 0
            delay = Self.regularInterval
        case .morePending:
            failures = 0
            delay = Self.delays[0]
        case .failed:
            delay = Self.delays[failures]
            failures = min(failures + 1, Self.delays.count - 1)
        case .deferred:
            delay = Self.delays[0]
        }
        lastCompletion = uptime.isFinite ? uptime : nil
        nextAttempt = uptime.isFinite ? uptime + delay : nil
    }
}
