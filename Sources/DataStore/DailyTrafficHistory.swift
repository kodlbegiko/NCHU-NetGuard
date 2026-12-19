import TrafficEngine

/// A calendar window of persisted, date-attributed traffic. Missing rows are not zero-byte samples.
public struct DailyTrafficHistory: Equatable, Sendable {
    public struct RecordedDay: Equatable, Sendable {
        public let dateKey: String
        public let totalBytes: UInt64
    }

    public let dateKeys: [String]
    public let recordedDays: [RecordedDay]

    public var missingDayCount: Int { dateKeys.count - recordedDays.count }

    public init(dateKeys: [String], rows: [DailyTrafficRow]) {
        self.dateKeys = dateKeys
        var totals: [String: UInt64] = [:]
        for row in rows where row.scope != CounterDayBoundary.unassignedScope {
            let (rx, rxOverflow) = totals[row.dateKey, default: 0].addingReportingOverflow(row.rxBytes)
            let (total, txOverflow) = rx.addingReportingOverflow(row.txBytes)
            totals[row.dateKey] = (rxOverflow || txOverflow) ? UInt64.max : total
        }
        recordedDays = dateKeys.compactMap { key in
            totals[key].map { RecordedDay(dateKey: key, totalBytes: $0) }
        }
    }
}
