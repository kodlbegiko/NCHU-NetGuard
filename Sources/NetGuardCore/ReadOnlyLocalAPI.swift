import Foundation
#if SWIFT_PACKAGE
import NetGuardProvider
#endif

public struct ReadOnlyAPIRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let method: String

    public init(schemaVersion: Int = 1, method: String) {
        self.schemaVersion = schemaVersion
        self.method = method
    }
}

public struct ReadOnlyStatusPayload: Codable, Equatable, Sendable {
    public let day: String
    public let receivedBytes: UInt64
    public let sentBytes: UInt64
    public let recordedHistoryDays: Int
    public let diagnosticSummary: String
    public let providers: [QuotaProviderDescriptor]

    public init(day: String, receivedBytes: UInt64, sentBytes: UInt64,
                recordedHistoryDays: Int, diagnosticSummary: String,
                providers: [QuotaProviderDescriptor]) {
        self.day = day
        self.receivedBytes = receivedBytes
        self.sentBytes = sentBytes
        self.recordedHistoryDays = recordedHistoryDays
        self.diagnosticSummary = diagnosticSummary
        self.providers = providers
    }
}

public struct ReadOnlyAPIResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let ok: Bool
    public let method: String
    public let errorCode: String?
    public let status: ReadOnlyStatusPayload?
    public let tools: [String]?

    public init(schemaVersion: Int = 1, ok: Bool, method: String,
                errorCode: String? = nil, status: ReadOnlyStatusPayload? = nil,
                tools: [String]? = nil) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.method = method
        self.errorCode = errorCode
        self.status = status
        self.tools = tools
    }
}

/// Strictly read-only local API / MCP query dispatcher.
/// Never mutates system settings, triggers network traffic, or exposes raw PII.
public enum ReadOnlyLocalAPI {
    public static let supportedMethods = [
        "mcp.tools.list",
        "netguard.diagnostics",
        "netguard.history.summary",
        "netguard.providers.list",
        "netguard.status"
    ]

    public static func handle(_ data: Data, snapshot: ReadOnlyStatusPayload) -> ReadOnlyAPIResponse {
        guard data.count <= 16_384,
              let request = try? JSONDecoder().decode(ReadOnlyAPIRequest.self, from: data) else {
            return ReadOnlyAPIResponse(ok: false, method: "unknown", errorCode: "invalid_request")
        }
        guard request.schemaVersion == 1 else {
            return ReadOnlyAPIResponse(ok: false, method: request.method, errorCode: "unsupported_schema")
        }
        switch request.method {
        case "mcp.tools.list":
            return ReadOnlyAPIResponse(ok: true, method: request.method, tools: supportedMethods)
        case "netguard.status", "netguard.history.summary", "netguard.diagnostics", "netguard.providers.list":
            return ReadOnlyAPIResponse(ok: true, method: request.method, status: snapshot)
        default:
            return ReadOnlyAPIResponse(ok: false, method: request.method, errorCode: "method_not_allowed")
        }
    }
}
