import Foundation

/// Counter deltas spanning a calendar boundary are measured, but cannot be split between dates.
public struct CounterDayBoundary: Sendable {
    /// Stored against the receiving sample date for traceability, not included in that day's attributed total.
    public static let unassignedScope = "crossDayUnassigned"
    private var priorDates: [String: String] = [:]

    public init() {}

    public mutating func reset() { priorDates.removeAll() }

    public mutating func interfacesCrossingDay(
        endingOn dateKey: String, sampledInterfaces: Set<String>
    ) -> Set<String> {
        let crossing = sampledInterfaces.filter { name in
            guard let old = priorDates[name] else { return false }
            return old != dateKey
        }
        for name in sampledInterfaces { priorDates[name] = dateKey }
        // A failed sample never erases a previous date: the next delta still spans it.
        return crossing
    }
}

/// The timer and saver race at quit, but only the first completion may answer AppKit.
public struct LedgerTerminationGate: Sendable {
    private var pending: UUID?

    public init() {}

    public mutating func begin() -> UUID? {
        guard pending == nil else { return nil }
        let ticket = UUID()
        pending = ticket
        return ticket
    }

    @discardableResult
    public mutating func finish(_ ticket: UUID) -> Bool {
        guard pending == ticket else { return false }
        pending = nil
        return true
    }
}
