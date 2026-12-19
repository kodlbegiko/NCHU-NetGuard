import Foundation

/// Temporary equality evidence only. Never persist or include the access-point identifier in logs.
public struct WiFiLinkEvidence: Sendable {
    private var identifier: String?
    private var sampledAt: TimeInterval?
    public init() {}

    public mutating func clear() {
        identifier = nil
        sampledAt = nil
    }

    /// Install a classification only when identity evidence agrees at both ends of a probe.
    @discardableResult
    public mutating func bind(before: String?, after: String?, at uptime: TimeInterval) -> Bool {
        guard let before, !before.isEmpty, before == after, uptime.isFinite, uptime >= 0 else {
            clear()
            return false
        }
        identifier = before
        sampledAt = uptime
        return true
    }

    /// A periodic identity-only observation may extend the same lease, never certify a changed link.
    public mutating func renew(matching newIdentifier: String?, at uptime: TimeInterval, maxAge: TimeInterval) -> Bool {
        guard isCurrent(at: uptime, maxAge: maxAge), let identifier, identifier == newIdentifier else { return false }
        sampledAt = uptime
        return true
    }

    public func isCurrent(at uptime: TimeInterval, maxAge: TimeInterval) -> Bool {
        guard identifier != nil, let sampledAt, uptime.isFinite,
              maxAge.isFinite, maxAge >= 0, uptime >= sampledAt else { return false }
        return uptime - sampledAt <= maxAge
    }
}
