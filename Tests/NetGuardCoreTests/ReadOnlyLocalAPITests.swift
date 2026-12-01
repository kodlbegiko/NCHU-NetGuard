import XCTest
@testable import NetGuardCore
@testable import NetGuardProvider

final class ReadOnlyLocalAPITests: XCTestCase {
    func testReadOnlyDispatchAndFailClosedRejections() throws {
        let provider = try QuotaProviderDescriptor(id: "nchu.dorm", displayName: "NCHU Dorm", policyVerified: false, resetTimeZoneID: "Asia/Taipei", supportsLiveReconciliation: false)
        let snapshot = ReadOnlyStatusPayload(
            day: "2026-12-02", receivedBytes: 1_024, sentBytes: 512,
            recordedHistoryDays: 33, diagnosticSummary: "ok", providers: [provider]
        )

        let toolsReq = try JSONEncoder().encode(ReadOnlyAPIRequest(method: "mcp.tools.list"))
        let toolsResp = ReadOnlyLocalAPI.handle(toolsReq, snapshot: snapshot)
        XCTAssertTrue(toolsResp.ok)
        XCTAssertEqual(toolsResp.tools, ReadOnlyLocalAPI.supportedMethods)

        let statusReq = try JSONEncoder().encode(ReadOnlyAPIRequest(method: "netguard.status"))
        let statusResp = ReadOnlyLocalAPI.handle(statusReq, snapshot: snapshot)
        XCTAssertTrue(statusResp.ok)
        XCTAssertEqual(statusResp.status, snapshot)

        // Mutation or unknown methods must fail closed.
        let mutateReq = try JSONEncoder().encode(ReadOnlyAPIRequest(method: "netguard.network.disable"))
        let mutateResp = ReadOnlyLocalAPI.handle(mutateReq, snapshot: snapshot)
        XCTAssertFalse(mutateResp.ok)
        XCTAssertEqual(mutateResp.errorCode, "method_not_allowed")

        let badSchema = try JSONEncoder().encode(ReadOnlyAPIRequest(schemaVersion: 99, method: "netguard.status"))
        let badSchemaResp = ReadOnlyLocalAPI.handle(badSchema, snapshot: snapshot)
        XCTAssertFalse(badSchemaResp.ok)
        XCTAssertEqual(badSchemaResp.errorCode, "unsupported_schema")

        let badJSON = ReadOnlyLocalAPI.handle(Data("not-json".utf8), snapshot: snapshot)
        XCTAssertFalse(badJSON.ok)
        XCTAssertEqual(badJSON.errorCode, "invalid_request")
    }
}
