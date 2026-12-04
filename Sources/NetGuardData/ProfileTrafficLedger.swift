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

    /// All CSV values are validated dates, byte counts, or fixed text.
    public func csv() -> String {
        let rows = days.reversed().map { row in
            [row.day, String(row.received + row.sent), String(row.received),
             String(row.sent), "recorded"].joined(separator: ",")
        }
        return (["date,total_bytes,download_bytes,upload_bytes,status"] + rows)
            .joined(separator: "\r\n") + "\r\n"
    }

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

    private struct Backup: Codable {
        struct Month: Codable {
            let month: String
            let days: [ProfileTrafficDay]
        }
        let version: Int
        let profile: SavedNetworkProfile
        let months: [Month]
    }

    /// Closed months come from their validated shards. The active month is
    /// supplied by the caller so it includes uncheckpointed observations.
    public static func backup(profile: SavedNetworkProfile, directory: URL,
                              current: ProfileTrafficLedger, to destination: URL) throws {
        guard current.file.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                != directory.resolvingSymlinksInPath().standardizedFileURL else {
            throw HistoryStoreError.invalidRecord
        }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            error.code == NSFileReadNoSuchFileError { names = [] }

        var months: [Backup.Month] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let month = String(name.dropLast(5))
            guard (try? validate(day: month + "-01", month: month)) != nil else { continue }
            guard month != current.month else { continue }
            let ledger = try Self(directory: directory, month: month)
            if let report = ledger.reading(profileID: profile.id) {
                months.append(.init(month: month, days: report.days))
            }
        }
        if let report = current.reading(profileID: profile.id) {
            months.append(.init(month: report.month, days: report.days))
        }
        let backup = Backup(version: 1, profile: profile, months: months.sorted { $0.month < $1.month })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(backup)
        _ = try decodeBackup(bytes)
        try HistoryFileAccess.publishNew(destination, data: bytes, limit: limit)
    }

    public static func readBackup(_ url: URL) throws -> (profile: SavedNetworkProfile, months: [ProfileTrafficMonth]) {
        guard let bytes = try HistoryFileAccess.read(url, limit: limit) else { throw HistoryStoreError.invalidRecord }
        return try decodeBackup(bytes)
    }

    private static func decodeBackup(_ bytes: Data) throws -> (profile: SavedNetworkProfile, months: [ProfileTrafficMonth]) {
        guard bytes.count <= limit else { throw HistoryStoreError.invalidRecord }
        let backup = try JSONDecoder().decode(Backup.self, from: bytes)
        guard backup.version == 1,
              SavedNetworkProfile.restore(try JSONEncoder().encode([backup.profile])) != nil
        else { throw HistoryStoreError.invalidRecord }
        var seen = Set<String>()
        let months = try backup.months.map { entry in
            guard seen.insert(entry.month).inserted, (1...31).contains(entry.days.count)
            else { throw HistoryStoreError.invalidRecord }
            var dates: [String: ProfileTrafficDay] = [:]
            for row in entry.days {
                try validate(day: row.day, month: entry.month)
                guard dates.updateValue(row, forKey: row.day) == nil else { throw HistoryStoreError.invalidRecord }
            }
            return try summarize(month: entry.month, days: dates)
        }
        return (backup.profile, months.sorted { $0.month < $1.month })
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
