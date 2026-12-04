import Foundation
import NetGuardCore
import XCTest

final class ProfileTrafficLedgerTests: XCTestCase {
    private let dorm = String(repeating: "a", count: 64)
    private let hotspot = String(repeating: "b", count: 64)
    private let month = "2026-12"
    private let day = "2026-12-02"

    func testRecoveryMergesMissingDaysAcrossMonthsAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        let profile = try XCTUnwrap(SavedNetworkProfile(id: dorm, ssid: "Dorm", alias: "Dorm",
                                                        category: .dorm, monthlyBudgetGB: 3))
        var november = try ProfileTrafficLedger(directory: source, month: "2026-11")
        try november.add(profileID: dorm, day: "2026-11-30", received: 30, sent: 3)
        try november.flush()
        var december = try ProfileTrafficLedger(directory: source, month: month)
        try december.add(profileID: dorm, day: day, received: 180, sent: 4)
        try december.add(profileID: dorm, day: "2026-12-03", received: 60, sent: 6)
        let export = root.appendingPathComponent("backup.json")
        try ProfileTrafficLedger.backup(profile: profile, directory: source, current: december, to: export)
        let backup = try ProfileTrafficLedger.previewRestore(from: export)
        XCTAssertEqual(backup.profile, profile)

        var current = try ProfileTrafficLedger(directory: destination, month: month)
        try current.add(profileID: dorm, day: day, received: 10, sent: 1)
        try current.add(profileID: hotspot, day: day, received: 20, sent: 2)
        try current.flush()
        var staleWriter = current
        try staleWriter.add(profileID: dorm, day: day, received: 5, sent: 0)
        XCTAssertThrowsError(try ProfileTrafficLedger.restore(backup, directory: destination, through: day))
        XCTAssertEqual(try ProfileTrafficLedger(directory: destination, month: month).reading(profileID: dorm)?.total, 11)

        let result = try ProfileTrafficLedger.restore(backup, directory: destination, through: "2026-12-05")
        XCTAssertEqual(result.restoredDays, 2)
        XCTAssertEqual(result.retainedDays, 1)
        try current.add(profileID: hotspot, day: day, received: 500, sent: 0)
        XCTAssertThrowsError(try current.flush())
        current = try ProfileTrafficLedger(directory: destination, month: month)
        XCTAssertEqual(current.reading(profileID: dorm)?.total, 77)
        XCTAssertEqual(current.reading(profileID: hotspot)?.total, 22)
        XCTAssertEqual(try ProfileTrafficLedger(directory: destination, month: "2026-11").reading(profileID: dorm)?.total, 33)
        try current.add(profileID: dorm, day: "2026-12-03", received: 5, sent: 0)
        try current.flush()

        let retry = try ProfileTrafficLedger.restore(backup, directory: destination, through: "2026-12-05")
        XCTAssertEqual(retry.restoredDays, 0)
        XCTAssertEqual(retry.retainedDays, 3)
        let reexport = root.appendingPathComponent("reexport.json")
        try ProfileTrafficLedger.backup(profile: profile, directory: destination, current: current, to: reexport)
        XCTAssertEqual(try ProfileTrafficLedger.readBackup(reexport).months.map(\.total), [33, 82])
    }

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

    func testWiredProfileRoundTripAndGatewayBoundary() throws {
        let label = SavedNetworkProfile.ethernetLabel
        let wired = try XCTUnwrap(SavedNetworkProfile(id: dorm, ssid: label, alias: "Dorm wired",
            category: .dorm, monthlyBudgetGB: 30, medium: .ethernet))
        let wifi = try XCTUnwrap(SavedNetworkProfile(id: hotspot, ssid: label, alias: "Dorm Wi-Fi", category: .external))
        let restored = try XCTUnwrap(SavedNetworkProfile.restore(JSONEncoder().encode([wired, wifi])))
        XCTAssertEqual(restored, [wired, wifi])
        XCTAssertEqual(SavedNetworkProfile.matching(restored, id: dorm, ssid: label, medium: .ethernet), wired)
        XCTAssertNil(SavedNetworkProfile.matching(restored, id: dorm, ssid: label))
        XCTAssertNil(SavedNetworkProfile.matching(restored, id: hotspot, ssid: label, medium: .ethernet))
        XCTAssertNil(SavedNetworkProfile.linking(restored, associationID: String(repeating: "c", count: 64),
            ssid: label, to: wired.id))

        let sample = ScopedInterfaceSample(counters: .init(interfaceID: "en4", received: 100, sent: 20),
            scope: .dorm, identity: "Ethernet|192.0.2.10", counterGeneration: "9")
        let delta = ScopedTrafficDelta(scope: .dorm, delta: .init(received: 100, sent: 20, quality: .measured))
        var meter = ProfileTrafficAttribution()
        XCTAssertNil(meter.ingest(profileID: wired.id, associationID: wired.id, sample: sample, delta: delta))
        XCTAssertEqual(meter.ingest(profileID: wired.id, associationID: wired.id, sample: sample, delta: delta), delta.delta)
        XCTAssertNil(meter.ingest(profileID: nil, associationID: nil, sample: sample, delta: delta))
        XCTAssertNil(meter.ingest(profileID: wired.id, associationID: wired.id, sample: sample, delta: delta))
        XCTAssertEqual(meter.ingest(profileID: wired.id, associationID: wired.id, sample: sample, delta: delta), delta.delta)
    }

    func testBudgetAcceptsFullWidthDigits() {
        XCTAssertEqual(SavedNetworkProfile.parseMonthlyBudget(" １００００ "), 10_000)
        XCTAssertEqual(SavedNetworkProfile.parseMonthlyBudget("１"), 1)
        XCTAssertNil(SavedNetworkProfile.parseMonthlyBudget("１.５"))
        XCTAssertNil(SavedNetworkProfile.parseMonthlyBudget("１０００１"))
        XCTAssertNil(SavedNetworkProfile.parseMonthlyBudget("０"))
    }

    func testMonthlyCSVPreservesMeasuredZeroAndOmitsUnobservedDays() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var ledger = try ProfileTrafficLedger(directory: path, month: month)
        try ledger.add(profileID: dorm, day: "2026-12-04", received: 4, sent: 5)
        try ledger.add(profileID: dorm, day: day, received: 0, sent: 0)
        XCTAssertEqual(ledger.reading(profileID: dorm)?.csv(), [
            "date,total_bytes,download_bytes,upload_bytes,status",
            "2026-12-02,0,0,0,recorded",
            "2026-12-04,9,4,5,recorded",
            ""
        ].joined(separator: "\r\n"))
    }

    func testBackupIncludesLiveAndClosedMonthsAndNoOtherProfiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("ledger", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try XCTUnwrap(SavedNetworkProfile(id: dorm, ssid: "Dorm", alias: "Dorm",
                                                       category: .dorm, monthlyBudgetGB: 20))
        let destination = root.appendingPathComponent("network-backup.json")
        var november = try ProfileTrafficLedger(directory: directory, month: "2026-11")
        try november.add(profileID: dorm, day: "2026-11-30", received: 4, sent: 5)
        try november.add(profileID: hotspot, day: "2026-11-30", received: 90, sent: 90)
        try november.flush()
        var current = try ProfileTrafficLedger(directory: directory, month: month)
        try current.add(profileID: dorm, day: day, received: 10, sent: 1)
        try current.flush()
        try current.add(profileID: dorm, day: day, received: 100, sent: 0)
        try current.add(profileID: hotspot, day: day, received: 10, sent: 10)

        try ProfileTrafficLedger.backup(profile: profile, directory: directory, current: current, to: destination)
        let restored = try ProfileTrafficLedger.readBackup(destination)
        XCTAssertEqual(restored.profile, profile)
        XCTAssertEqual(restored.months.map(\.month), ["2026-11", month])
        XCTAssertEqual(restored.months.map(\.received), [4, 110])
        XCTAssertEqual(restored.months.map(\.sent), [5, 1])
        XCTAssertFalse(String(decoding: try Data(contentsOf: destination), as: UTF8.self).contains(hotspot))
        XCTAssertEqual(try ProfileTrafficLedger(directory: directory, month: month).reading(profileID: dorm)?.received, 10)

        XCTAssertThrowsError(try ProfileTrafficLedger.backup(profile: profile, directory: directory,
                                                            current: current, to: destination))
        XCTAssertThrowsError(try ProfileTrafficLedger.backup(profile: profile, directory: directory, current: current,
                                                            to: directory.appendingPathComponent("2026-10.json")))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["ledger", "network-backup.json"])
        let untouched = try ProfileTrafficLedger.readBackup(destination)
        XCTAssertEqual(untouched.profile, restored.profile)
        XCTAssertEqual(untouched.months, restored.months)
    }

    func testEmptyBackupAndDuplicateMonthValidation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("missing", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try XCTUnwrap(SavedNetworkProfile(id: dorm, ssid: "Dorm", alias: "Dorm", category: .dorm))
        let current = try ProfileTrafficLedger(directory: directory, month: month)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("network-backup.json")
        try ProfileTrafficLedger.backup(profile: profile, directory: directory, current: current, to: destination)
        XCTAssertTrue(try ProfileTrafficLedger.readBackup(destination).months.isEmpty)
        let profileObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        let entry: [String: Any] = ["month": month, "days": [["day": day, "received": 1, "sent": 0]]]
        let duplicate: [String: Any] = ["version": 1, "profile": profileObject, "months": [entry, entry]]
        let invalid = root.appendingPathComponent("invalid.json")
        try JSONSerialization.data(withJSONObject: duplicate).write(to: invalid)
        XCTAssertThrowsError(try ProfileTrafficLedger.readBackup(invalid))
    }
}
