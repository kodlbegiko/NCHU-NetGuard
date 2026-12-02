import Foundation
import NetGuardCore
import XCTest

final class ProfileTrafficLedgerTests: XCTestCase {
    private let dorm = String(repeating: "a", count: 64)
    private let hotspot = String(repeating: "b", count: 64)
    private let month = "2026-12"
    private let day = "2026-12-02"

    func testDormHotspotDormResumesAfterReconnectAndRelaunch() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var ledger = try ProfileTrafficLedger(directory: path, month: month)
        var profileMeter = ProfileTrafficAttribution()
        var scopedMeter = ScopedCounterAccumulator()
        let sequence: [(String?, UInt64, UInt64)] = [
            (dorm, 0, 0), (dorm, 100, 20),
            (hotspot, 1_000, 200), (hotspot, 1_300, 260),
            (nil, 2_000, 600),
            (dorm, 3_000, 800), (dorm, 3_050, 810),
        ]
        for (index, reading) in sequence.enumerated() {
            // A shared interface, address and scope cannot distinguish these networks.
            let sample = ScopedInterfaceSample(
                counters: InterfaceCounters(interfaceID: "en0", received: reading.1, sent: reading.2),
                scope: .unknown, identity: "Wi-Fi|192.0.2.10", counterGeneration: "6")
            let deltas = scopedMeter.ingest([sample], day: day, uptime: Double(index + 1))
            if let bytes = profileMeter.ingest(profileID: reading.0, associationID: reading.0, sample: sample, delta: deltas["en0"]),
               let id = reading.0 {
                try ledger.add(profileID: id, day: day, received: bytes.received, sent: bytes.sent)
            }
            if index == 3 {
                try ledger.flush()
                ledger = try ProfileTrafficLedger(directory: path, month: month)
            }
        }
        try ledger.flush()
        let reloaded = try ProfileTrafficLedger(directory: path, month: month)
        let dormUsage = try XCTUnwrap(reloaded.reading(profileID: dorm))
        let hotspotUsage = try XCTUnwrap(reloaded.reading(profileID: hotspot))
        XCTAssertEqual(dormUsage.received, 150)
        XCTAssertEqual(dormUsage.sent, 30)
        XCTAssertEqual(hotspotUsage.received, 300)
        XCTAssertEqual(hotspotUsage.sent, 60)
        XCTAssertEqual(dormUsage.remaining(monthlyGB: 2), 1_999_999_820)
        XCTAssertEqual(hotspotUsage.remaining(monthlyGB: 1), 999_999_640)
        XCTAssertNil(hotspotUsage.remaining(monthlyGB: UInt64.max))
    }

    func testExplicitHotspotLinkPreservesProfileAndDropsAssociationBoundary() throws {
        let newAssociation = String(repeating: "c", count: 64)
        let dormProfile = try XCTUnwrap(SavedNetworkProfile(id: dorm, ssid: "Dorm", alias: "Dorm", category: .dorm))
        let hotProfile = try XCTUnwrap(SavedNetworkProfile(id: hotspot, ssid: "Phone", alias: "Hotspot",
                                                          category: .external, monthlyBudgetGB: 1))
        let profiles = [dormProfile, hotProfile]
        XCTAssertNil(SavedNetworkProfile.matching(profiles, id: newAssociation, ssid: "Phone"))
        XCTAssertNil(SavedNetworkProfile.linking(profiles, associationID: newAssociation, ssid: "Other", to: hotspot))
        XCTAssertNil(SavedNetworkProfile.linking(profiles, associationID: dorm, ssid: "Phone", to: hotspot))

        let updated = try XCTUnwrap(SavedNetworkProfile.linking(profiles, associationID: newAssociation,
                                                              ssid: "Phone", to: hotspot))
        let restored = try XCTUnwrap(SavedNetworkProfile.restore(JSONEncoder().encode(updated)))
        XCTAssertEqual(restored.count, profiles.count)
        XCTAssertEqual(restored[0], dormProfile)
        XCTAssertEqual(SavedNetworkProfile.matching(restored, id: hotspot, ssid: "Phone"), restored[1])
        XCTAssertEqual(SavedNetworkProfile.matching(restored, id: newAssociation, ssid: "Phone")?.id, hotspot)
        XCTAssertEqual(restored[1].monthlyBudgetGB, 1)
        XCTAssertNil(SavedNetworkProfile.matching(restored, id: newAssociation, ssid: "Other"))
        XCTAssertNil(SavedNetworkProfile.restore(try JSONEncoder().encode([dormProfile, restored[1],
            XCTUnwrap(SavedNetworkProfile(id: newAssociation, ssid: "Other", alias: "Other", category: .unknown))])))

        let sample = ScopedInterfaceSample(counters: .init(interfaceID: "en0", received: 100, sent: 20),
                                           scope: .external, identity: "Wi-Fi|192.0.2.10", counterGeneration: "6")
        let delta = ScopedTrafficDelta(scope: .external, delta: .init(received: 100, sent: 20, quality: .measured))
        var meter = ProfileTrafficAttribution()
        XCTAssertNil(meter.ingest(profileID: hotspot, associationID: hotspot, sample: sample, delta: delta))
        XCTAssertNil(meter.ingest(profileID: hotspot, associationID: newAssociation, sample: sample, delta: delta))
        XCTAssertEqual(meter.ingest(profileID: hotspot, associationID: newAssociation, sample: sample, delta: delta), delta.delta)
    }

    func testBudgetMigrationMonthBoundaryAndConcurrentWrite() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let oldDefaults = try JSONSerialization.data(withJSONObject: [
            ["id": dorm, "ssid": "Dorm", "alias": "Dorm", "category": "dorm"]
        ])
        XCTAssertNil(try XCTUnwrap(SavedNetworkProfile.restore(oldDefaults)?.first).monthlyBudgetGB)
        XCTAssertNil(SavedNetworkProfile(id: dorm, ssid: "Dorm", alias: "Dorm", category: .dorm, monthlyBudgetGB: 0))

        var writer = try ProfileTrafficLedger(directory: path, month: month)
        var other = try ProfileTrafficLedger(directory: path, month: month)
        XCTAssertNil(writer.reading(profileID: dorm))
        XCTAssertThrowsError(try writer.add(profileID: dorm, day: "2027-01-01", received: 1, sent: 0))
        try writer.add(profileID: dorm, day: day, received: 0, sent: 0)
        XCTAssertEqual(writer.reading(profileID: dorm)?.total, 0)
        try writer.add(profileID: dorm, day: "2026-12-03", received: 1_000_000_000, sent: 1)
        try writer.flush()
        try other.add(profileID: hotspot, day: day, received: 50, sent: 0)
        XCTAssertThrowsError(try other.flush())
        let restored = try ProfileTrafficLedger(directory: path, month: month)
        XCTAssertNil(restored.reading(profileID: hotspot))
        XCTAssertEqual(restored.reading(profileID: dorm)?.remaining(monthlyGB: 1), 0)
        XCTAssertEqual(restored.reading(profileID: dorm)?.days.map(\.day), ["2026-12-03", day])
        XCTAssertNil(try ProfileTrafficLedger(directory: path, month: "2027-01").reading(profileID: dorm))
    }
}
