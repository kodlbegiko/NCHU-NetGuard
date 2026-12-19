import Foundation
import NetGuardCore

public enum QuotaNotificationDirection: String, Sendable, Equatable {
    case download, upload
}

public struct QuotaNotificationCandidate: Sendable, Equatable {
    public let dayKey: String
    public let scope: QuotaScope
    public let direction: QuotaNotificationDirection
    public let percent: Int

    public var laneID: String { "quota.v1.\(dayKey).\(scope.rawValue).\(direction.rawValue)" }
    public var requestID: String { "\(laneID).\(percent)" }
    public func isNew(after acceptedPercent: Int) -> Bool { percent > acceptedPercent }
}

public enum QuotaNotificationPlanner {
    public static let tiers = [95, 85, 70]

    public static func candidates(
        dayKey: String, profile: QuotaProfile, used: ScopedTrafficBytes, freshness: DataFreshness
    ) -> [QuotaNotificationCandidate] {
        guard freshness == .fresh,
              profile.scope == .dormWired || profile.scope == .campusWifi,
              isCanonicalDay(dayKey) else { return [] }

        let inputs: [(QuotaNotificationDirection, UInt64, UInt64?)] = [
            (.download, used.rx, profile.downloadLimitBytes),
            (.upload, used.tx, profile.uploadLimitBytes)
        ]
        return inputs.compactMap { direction, consumed, possibleLimit in
            guard let limit = possibleLimit, limit > 0,
                  let percent = tiers.first(where: { percent in
                      let p = UInt64(percent)
                      // ceil(limit * p / 100), without overflowing UInt64.
                      return consumed >= (limit / 100) * p + ((limit % 100) * p + 99) / 100
                  }) else { return nil }
            return QuotaNotificationCandidate(dayKey: dayKey, scope: profile.scope, direction: direction, percent: percent)
        }
    }

    private static func isCanonicalDay(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return false }
        func integer(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let digit = bytes[index]
                guard 48...57 ~= digit else { return nil }
                value = value * 10 + Int(digit - 48)
            }
            return value
        }
        guard let year = integer(0..<4), year > 0,
              let month = integer(5..<7), (1...12).contains(month),
              let day = integer(8..<10), day > 0 else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let monthDays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return day <= monthDays[month - 1]
    }
}
