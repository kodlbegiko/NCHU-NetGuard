import Foundation
#if SWIFT_PACKAGE
import NetGuardTraffic
#endif

public struct ProfileTrafficDay: Codable, Equatable, Identifiable, Sendable {
    public let day: String
    public let received: UInt64
    public let sent: UInt64
    public var id: String { day }
}

public struct ProfileTrafficMonth: Equatable, Sendable {
    public let month: String
    public let days: [ProfileTrafficDay]
    public let received: UInt64
    public let sent: UInt64
    public var total: UInt64 { received + sent }

    public func remaining(monthlyGB: UInt64) -> UInt64? {
        guard SavedNetworkProfile.validBudget(monthlyGB) else { return nil }
        let limit = monthlyGB * 1_000_000_000
        return total >= limit ? 0 : limit - total
    }
}

/// A private month shard with an atomic checkpoint. All operations are on the
/// app's sampling thread. A failed checkpoint leaves the original file intact
/// or its durability unknown, so the caller must stop writes to that shard.
public struct ProfileTrafficLedger: Sendable {
    private struct Document: Codable {
        var version = 1
        var profiles: [String: [String: ProfileTrafficDay]] = [:]
    }

    public let month: String
    private let file: URL
    private static let limit = 4_194_304
    private var expected: Data?
    private var document: Document
    private var dirty = false

    public init(directory: URL, month: String) throws {
        try Self.validate(day: month + "-01", month: month)
        self.month = month
        file = directory.appendingPathComponent(month + ".json")
        expected = try HistoryFileAccess.read(file, limit: Self.limit)
        guard let expected else {
            document = Document()
            return
        }
        document = try JSONDecoder().decode(Document.self, from: expected)
        guard document.version == 1 else { throw HistoryStoreError.invalidRecord }
        for (id, days) in document.profiles {
            guard SavedNetworkProfile.validID(id) else { throw HistoryStoreError.invalidRecord }
            for (day, row) in days {
                guard day == row.day else { throw HistoryStoreError.invalidRecord }
                try Self.validate(day: day, month: month)
            }
            _ = try Self.summarize(month: month, days: days)
        }
    }

    public func reading(profileID: String) -> ProfileTrafficMonth? {
        guard let days = document.profiles[profileID], !days.isEmpty else { return nil }
        return try? Self.summarize(month: month, days: days)
    }

    public mutating func add(profileID: String, day: String, received: UInt64, sent: UInt64) throws {
        guard SavedNetworkProfile.validID(profileID) else { throw HistoryStoreError.invalidRecord }
        try Self.validate(day: day, month: month)
        var days = document.profiles[profileID] ?? [:]
        let old = days[day]
        guard old == nil || received != 0 || sent != 0 else { return }
        let (rx, rxOverflow) = (old?.received ?? 0).addingReportingOverflow(received)
        let (tx, txOverflow) = (old?.sent ?? 0).addingReportingOverflow(sent)
        guard !rxOverflow, !txOverflow else { throw HistoryStoreError.invalidRecord }
        days[day] = ProfileTrafficDay(day: day, received: rx, sent: tx)
        _ = try Self.summarize(month: month, days: days)
        document.profiles[profileID] = days
        dirty = true
    }

    public mutating func flush() throws {
        guard dirty else { return }
        let data = try JSONEncoder().encode(document)
        try HistoryFileAccess.replaceIfUnchanged(file, expected: expected, data: data, limit: Self.limit)
        expected = data
        dirty = false
    }

    private static func validate(day: String, month: String) throws {
        guard month.utf8.count == 7, day.hasPrefix(month + "-") else {
            throw HistoryStoreError.invalidRecord
        }
        _ = try HistoryDay(day: day, total: 0, download: nil, upload: nil)
    }

    private static func summarize(month: String, days: [String: ProfileTrafficDay]) throws -> ProfileTrafficMonth {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        for row in days.values {
            let (rx, rxOverflow) = received.addingReportingOverflow(row.received)
            let (tx, txOverflow) = sent.addingReportingOverflow(row.sent)
            let (total, totalOverflow) = rx.addingReportingOverflow(tx)
            guard !rxOverflow, !txOverflow, !totalOverflow, total <= DailyTrafficLedger.maximumTotal else {
                throw HistoryStoreError.invalidRecord
            }
            received = rx; sent = tx
        }
        return .init(month: month, days: days.values.sorted { $0.day > $1.day }, received: received, sent: sent)
    }
}
