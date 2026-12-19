import Foundation

/// Build metadata safe to show or copy for support. No hosts, paths or user settings.
public struct NativeBuildIdentity: Codable, Equatable, Sendable {
    public enum SourceState: String, Codable, Sendable {
        case clean
        case modified
        case unknown
    }

    public let version: String?
    public let bundleBuild: String?
    public let gitCommit: String?
    public let sourceState: SourceState

    public init(info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String
        bundleBuild = info["CFBundleVersion"] as? String
        if let value = info["NetGuardBuildRevision"] as? String,
           (value.utf8.count == 40 || value.utf8.count == 64),
           value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
           let raw = info["NetGuardBuildSourceState"] as? String,
           let state = SourceState(rawValue: raw), state != .unknown {
            gitCommit = value
            sourceState = state
        } else {
            gitCommit = nil
            sourceState = .unknown
        }
    }

    public static var current: Self {
        Self(info: Bundle.main.infoDictionary ?? [:])
    }
}
