import Foundation

/// Directional on-device usage for a single scope and local calendar day.
public struct ScopedTrafficBytes: Equatable, Sendable {
    public let rx: UInt64
    public let tx: UInt64

    public init(rx: UInt64 = 0, tx: UInt64 = 0) {
        self.rx = rx
        self.tx = tx
    }

    public func adding(_ other: Self) -> Self {
        func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
            let (value, overflow) = a.addingReportingOverflow(b)
            return overflow ? .max : value
        }
        return Self(rx: sum(rx, other.rx), tx: sum(tx, other.tx))
    }
}

/// Keeps a previous process's saved base separate from this process's observed deltas.
/// Only dated, restored snapshots may be persisted; an async read/write never retags traffic.
public struct ScopedDailyLedger: Sendable {
    public struct Write: Equatable, Sendable {
        public let dateKey: String
        public let totals: [String: ScopedTrafficBytes]
    }

    private struct Day: Sendable {
        var totals: [String: ScopedTrafficBytes] = [:]
        var persisted: [String: ScopedTrafficBytes] = [:]
        var restored = false
    }

    public private(set) var dateKey: String?
    private var days: [String: Day] = [:]

    public init() {}

    public var totals: [String: ScopedTrafficBytes] {
        dateKey.flatMap { days[$0]?.totals } ?? [:]
    }

    public var needsRestore: Bool {
        dateKey.flatMap { days[$0].map { !$0.restored } } ?? false
    }

    public var datesToRestore: [String] {
        days.keys.filter { days[$0]?.restored == false }.sorted()
    }

    @discardableResult
    public mutating func startDay(_ next: String) -> Bool {
        guard dateKey != next else { return false }
        let old = dateKey
        dateKey = next
        if days[next] == nil { days[next] = Day() }
        if let old { pruneClosedDay(old) }
        return true
    }

    public mutating func record(scope: String, bytes: ScopedTrafficBytes) {
        guard let dateKey, bytes != ScopedTrafficBytes() else { return }
        let existing = days[dateKey]?.totals[scope] ?? ScopedTrafficBytes()
        days[dateKey]?.totals[scope] = existing.adding(bytes)
    }

    /// Applies the previously persisted base once, including when the read finishes after midnight.
    /// A closed day's result can only update that closed day, never the active one.
    @discardableResult
    public mutating func restore(dateKey: String, base: [String: ScopedTrafficBytes]) -> Bool {
        guard var day = days[dateKey], !day.restored else { return false }
        day.restored = true
        day.persisted = base
        for (scope, bytes) in base {
            day.totals[scope] = bytes.adding(day.totals[scope] ?? ScopedTrafficBytes())
        }
        days[dateKey] = day
        pruneClosedDay(dateKey)
        return true
    }

    public var pendingWrites: [Write] {
        days.keys.sorted().compactMap { key in
            guard let day = days[key], day.restored else { return nil }
            let changed = day.totals.filter { day.persisted[$0.key] != $0.value && $0.value != ScopedTrafficBytes() }
            return changed.isEmpty ? nil : Write(dateKey: key, totals: changed)
        }
    }

    public mutating func acknowledge(_ write: Write) {
        guard var day = days[write.dateKey], day.restored else { return }
        for (scope, bytes) in write.totals { day.persisted[scope] = bytes }
        days[write.dateKey] = day
        pruneClosedDay(write.dateKey)
    }

    private mutating func pruneClosedDay(_ key: String) {
        guard key != dateKey, let day = days[key] else { return }
        if day.totals.isEmpty || (day.restored && day.totals == day.persisted) {
            days.removeValue(forKey: key)
        }
    }
}
