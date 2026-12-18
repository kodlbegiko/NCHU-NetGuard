import Foundation
import XCTest
@testable import NetGuardCore

final class NetGuardCoreTests: XCTestCase {

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func testAllEightContractsRoundTripJSON() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_796_716_800)
        let encoder = makeEncoder()
        let decoder = makeDecoder()

        let traffic = TrafficSnapshot(
            interfaceName: "en5",
            rxBytes: 1_048_576,
            txBytes: 262_144,
            capturedAt: fixedDate,
            monotonicSeconds: 1234.5,
            source: .interfaceCounter,
            freshness: .fresh
        )
        XCTAssertEqual(try decoder.decode(TrafficSnapshot.self, from: encoder.encode(traffic)), traffic)
        XCTAssertEqual(traffic.totalBytes, 1_310_720)

        let network = NetworkSnapshot(
            capturedAt: fixedDate,
            primaryInterface: "en5",
            interfaces: [
                InterfaceDescriptor(name: "en5", serviceName: "USB LAN", ipv4Address: "140.120.1.10", isWifi: false, isUp: true),
                InterfaceDescriptor(name: "en0", serviceName: "Wi-Fi", ipv4Address: "10.10.1.20", isWifi: true, isUp: true)
            ],
            defaultGatewayIPv4: "140.120.1.254",
            dnsServers: ["140.120.1.2"],
            hasActiveVPN: false,
            reachability: .reachable
        )
        XCTAssertEqual(try decoder.decode(NetworkSnapshot.self, from: encoder.encode(network)), network)

        let quota = QuotaProfile.nchuDormWiredBaseline
        XCTAssertEqual(try decoder.decode(QuotaProfile.self, from: encoder.encode(quota)), quota)
        XCTAssertEqual(quota.downloadLimitBytes, 7 * QuotaProfile.bytesPerBinaryGiB)
        XCTAssertEqual(quota.uploadLimitBytes, 4 * QuotaProfile.bytesPerBinaryGiB)
        XCTAssertEqual(quota.totalLimitBytes, 11 * QuotaProfile.bytesPerBinaryGiB)

        let decision = PolicyDecision(
            id: "dec-001",
            decidedAt: fixedDate,
            severity: .warning,
            actionKind: .notifyOnly,
            reason: "Download usage crossed 85% threshold",
            priority: 10,
            requiresAuthorization: false,
            dryRunOnly: true
        )
        XCTAssertEqual(try decoder.decode(PolicyDecision.self, from: encoder.encode(decision)), decision)

        let action = NetworkAction(
            id: "act-001",
            kind: .reorderServices,
            targetService: "Wi-Fi",
            preconditions: ["wifi_reachable"],
            postconditions: ["primary_interface_is_wifi"]
        )
        XCTAssertEqual(try decoder.decode(NetworkAction.self, from: encoder.encode(action)), action)

        let recovery = RecoverySnapshot(
            transactionID: "tx-001",
            capturedAt: fixedDate,
            owner: "RecoveryEngine",
            serviceOrder: ["USB LAN", "Wi-Fi"],
            additionalRoutesByService: ["USB LAN": []],
            verified: true
        )
        XCTAssertEqual(try decoder.decode(RecoverySnapshot.self, from: encoder.encode(recovery)), recovery)

        let workflow = ProtectedWorkflow(
            id: "wf-dev",
            name: "Developer Session",
            matchKeywords: ["git", "ssh", "codex"],
            optIn: true,
            expiresAt: fixedDate.addingTimeInterval(3600)
        )
        XCTAssertEqual(try decoder.decode(ProtectedWorkflow.self, from: encoder.encode(workflow)), workflow)
        XCTAssertTrue(workflow.isActive(at: fixedDate))
        XCTAssertFalse(workflow.isActive(at: fixedDate.addingTimeInterval(3600)))

        let event = EventRecord(
            id: "evt-001",
            timestamp: fixedDate,
            category: .security,
            reason: "TLS check failed; marked provider status unknown",
            outcome: .unknown,
            redacted: true,
            metadata: ["host": "top100.nchu.edu.tw"]
        )
        XCTAssertEqual(try decoder.decode(EventRecord.self, from: encoder.encode(event)), event)
    }

    func testLegacyStateAdapterClampsAndConvertsToIntegerBytes() throws {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/legacy_state_sample.json")
        let data = try Data(contentsOf: fixtureURL)
        let legacy = try JSONDecoder().decode(LegacyTrafficState.self, from: data)

        let snapshots = legacy.toSnapshots(capturedAt: Date(timeIntervalSince1970: 1_796_716_800), monotonicSeconds: 10.0)
        XCTAssertEqual(snapshots.count, 3)
        XCTAssertEqual(snapshots[0].interfaceName, "en5")
        XCTAssertEqual(snapshots[0].rxBytes, 3_221_225_472)
        XCTAssertEqual(snapshots[0].txBytes, 536_870_912)
        XCTAssertEqual(snapshots[0].freshness, .stale)

        let negative = LegacyTrafficState(date: "2026-12-08", dormIn: -100.0, dormOut: .nan)
        let clamped = negative.toSnapshots(capturedAt: Date(timeIntervalSince1970: 0), monotonicSeconds: 0)
        XCTAssertEqual(clamped[0].rxBytes, 0)
        XCTAssertEqual(clamped[0].txBytes, 0)

        let overflow = LegacyTrafficState(date: "2026-12-08", dormIn: 1e30, dormOut: .infinity)
        let clampedOverflow = overflow.toSnapshots(capturedAt: Date(timeIntervalSince1970: 0), monotonicSeconds: 0)
        XCTAssertEqual(clampedOverflow[0].rxBytes, UInt64.max)
        XCTAssertEqual(clampedOverflow[0].txBytes, 0)

        // Partial legacy v3.x JSON missing wifi/ext fields must decode with 0 defaults
        let partialJSON = #"{"date":"2026-12-09","dorm_in":123456.0}"#.data(using: .utf8)!
        let partial = try JSONDecoder().decode(LegacyTrafficState.self, from: partialJSON)
        XCTAssertEqual(partial.date, "2026-12-09")
        XCTAssertEqual(partial.dormIn, 123456.0)
        XCTAssertEqual(partial.wifiIn, 0)
        XCTAssertEqual(partial.extIn, 0)
    }

    func testProtectedWorkflowDefaultsOffUntilOptIn() {
        let now = Date(timeIntervalSince1970: 1_796_716_800)
        let wf = ProtectedWorkflow(id: "wf-1", name: "Test", matchKeywords: ["ssh"])
        XCTAssertFalse(wf.optIn)
        XCTAssertFalse(wf.isActive(at: now))
    }

    func testBoundedSubprocessEnforcesTimeout() async {
        do {
            _ = try await BoundedSubprocess.run("/bin/sleep", arguments: ["5"], timeoutSeconds: 0.2)
            XCTFail("Expected timeout error")
        } catch let err as NetGuardError {
            if case .commandFailed(_, let exitCode, _) = err {
                XCTAssertEqual(exitCode, -2)
            } else {
                XCTFail("Unexpected NetGuardError: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
