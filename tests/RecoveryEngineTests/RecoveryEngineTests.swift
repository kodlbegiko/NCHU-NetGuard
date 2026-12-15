import Foundation
import NetGuardCore
import PlatformAdapters
import XCTest
@testable import RecoveryEngine

actor MockNetworkMutationAdapter: NetworkMutationAdapter {
    var services: [String]
    var disabled: Set<String>
    var routesByService: [String: [String]]
    var failNextReorder: Bool = false
    var failAllReorders: Bool = false
    var corruptPostconditionOnReorder: Bool = false
    var failNextDisable: Bool = false
    var corruptPostconditionOnEnable: Bool = false

    init(
        services: [String] = ["USB LAN", "Wi-Fi"],
        disabled: Set<String> = [],
        routesByService: [String: [String]] = ["USB LAN": [], "Wi-Fi": []]
    ) {
        self.services = services
        self.disabled = disabled
        self.routesByService = routesByService
    }

    func setFailNextReorder(_ value: Bool) { failNextReorder = value }
    func setFailAllReorders(_ value: Bool) { failAllReorders = value }
    func setCorruptPostcondition(_ value: Bool) { corruptPostconditionOnReorder = value }
    func setFailNextDisable(_ value: Bool) { failNextDisable = value }
    func setCorruptPostconditionOnEnable(_ value: Bool) { corruptPostconditionOnEnable = value }

    func currentServiceOrder() async throws -> [String] {
        services
    }

    func currentDisabledServices() async throws -> [String] {
        Array(disabled).sorted()
    }

    func currentAdditionalRoutes(service: String) async throws -> [String] {
        routesByService[service] ?? []
    }

    func reorderServices(_ orderedServices: [String]) async throws {
        if failAllReorders {
            throw NetGuardError.commandFailed(executable: "networksetup", exitCode: 1, stderr: "injected persistent failure")
        }
        if failNextReorder {
            failNextReorder = false
            throw NetGuardError.commandFailed(executable: "networksetup", exitCode: 1, stderr: "injected transient failure")
        }
        if corruptPostconditionOnReorder {
            corruptPostconditionOnReorder = false
            // Simulate external interference leaving order mismatched
            services = ["Unexpected Service"]
            return
        }
        services = orderedServices
    }

    func setAdditionalRoutes(service: String, routes: [String]) async throws {
        routesByService[service] = routes
    }

    func clearAdditionalRoutes(service: String) async throws {
        routesByService[service] = []
    }

    func enableService(_ service: String) async throws {
        if !corruptPostconditionOnEnable {
            disabled.remove(service)
        }
    }

    func disableService(_ service: String) async throws {
        if failNextDisable {
            failNextDisable = false
            throw NetGuardError.commandFailed(executable: "networksetup", exitCode: 1, stderr: "injected disable failure")
        }
        disabled.insert(service)
    }
}

final class RecoveryEngineTests: XCTestCase {

    func testDryRunAndUnauthorizedDoNotMutateState() async throws {
        let adapter = MockNetworkMutationAdapter()
        let store = InMemoryRecoverySnapshotStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a1", kind: .reorderServices, targetService: "Wi-Fi")

        let dry = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: true))
        XCTAssertEqual(dry.outcome, .observed)
        let orderAfterDry = try await adapter.currentServiceOrder()
        XCTAssertEqual(orderAfterDry, ["USB LAN", "Wi-Fi"])

        let unauth = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: false, dryRun: false))
        XCTAssertEqual(unauth.outcome, .failed)
        let orderAfterUnauth = try await adapter.currentServiceOrder()
        XCTAssertEqual(orderAfterUnauth, ["USB LAN", "Wi-Fi"])
    }

    func testAuthorizedMutationCommitsAndClearsPendingSnapshot() async throws {
        let adapter = MockNetworkMutationAdapter()
        let store = InMemoryRecoverySnapshotStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a2", kind: .reorderServices, targetService: "Wi-Fi")
        let result = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: false))

        XCTAssertEqual(result.outcome, .succeeded)
        XCTAssertFalse(result.enteredSafeMode)
        let order = try await adapter.currentServiceOrder()
        XCTAssertEqual(order, ["Wi-Fi", "USB LAN"])
        let pending = try await store.loadPending()
        XCTAssertNil(pending)
    }

    func testPostconditionMismatchTriggersAutomaticRollback() async throws {
        let adapter = MockNetworkMutationAdapter(services: ["USB LAN", "Wi-Fi"])
        await adapter.setCorruptPostcondition(true)
        let store = InMemoryRecoverySnapshotStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a3", kind: .reorderServices, targetService: "Wi-Fi")
        let result = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: false))

        XCTAssertEqual(result.outcome, .rolledBack)
        XCTAssertFalse(result.enteredSafeMode)
        let restoredOrder = try await adapter.currentServiceOrder()
        XCTAssertEqual(restoredOrder, ["USB LAN", "Wi-Fi"])
    }

    func testRollbackFailureEngagesSafeModeAndBlocksSubsequentMutations() async throws {
        let adapter = MockNetworkMutationAdapter(services: ["USB LAN", "Wi-Fi"])
        await adapter.setFailAllReorders(true)
        let store = InMemoryRecoverySnapshotStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a4", kind: .reorderServices, targetService: "Wi-Fi")
        let failed = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: false))
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertTrue(failed.enteredSafeMode)

        let isSafe = await coordinator.isInSafeMode
        XCTAssertTrue(isSafe)

        // Subsequent mutations must be deferred while Safe Mode is active
        await adapter.setFailAllReorders(false)
        let blocked = await coordinator.execute(MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: false))
        XCTAssertEqual(blocked.outcome, .deferred)

        await coordinator.exitSafeModeManually()
        let isSafeAfterClear = await coordinator.isInSafeMode
        XCTAssertFalse(isSafeAfterClear)
    }

    func testCrashRecoveryFromFileSnapshotStore() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let snapshotFile = tmpDir.appendingPathComponent("pending_snapshot.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = FileRecoverySnapshotStore(fileURL: snapshotFile)
        let crashedSnapshot = RecoverySnapshot(
            transactionID: "tx-crash-1",
            capturedAt: Date(timeIntervalSince1970: 1_796_716_800),
            owner: "TransactionalRecoveryCoordinator",
            serviceOrder: ["USB LAN", "Wi-Fi"],
            additionalRoutesByService: ["USB LAN": ["140.120.0.0/16"], "Wi-Fi": []],
            verified: true
        )
        try await store.save(crashedSnapshot)

        let adapter = MockNetworkMutationAdapter(services: ["Wi-Fi", "USB LAN"], routesByService: ["USB LAN": [], "Wi-Fi": []])
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let detected = try await coordinator.checkForCrashRecovery()
        XCTAssertEqual(detected?.transactionID, "tx-crash-1")
        let safeModeActive = await coordinator.isInSafeMode
        XCTAssertTrue(safeModeActive)

        let recovery = try await coordinator.recoverFromPendingSnapshot()
        XCTAssertEqual(recovery.outcome, .rolledBack)
        XCTAssertFalse(recovery.enteredSafeMode)
        let order = try await adapter.currentServiceOrder()
        let routes = try await adapter.currentAdditionalRoutes(service: "USB LAN")
        XCTAssertEqual(order, ["USB LAN", "Wi-Fi"])
        XCTAssertEqual(routes, ["140.120.0.0/16"])
    }

    func testMacOSNetworkAdapterParsersWithoutHostMutation() {
        let servicesOutput = """
        An asterisk (*) denotes that a network service is disabled.
        USB 10/100/1000 LAN
        Wi-Fi
        *Thunderbolt Bridge
        """
        XCTAssertEqual(MacOSNetworkAdapter.parseServiceList(servicesOutput), ["USB 10/100/1000 LAN", "Wi-Fi", "Thunderbolt Bridge"])
        XCTAssertEqual(MacOSNetworkAdapter.parseDisabledServices(servicesOutput), ["Thunderbolt Bridge"])

        XCTAssertEqual(
            MacOSNetworkAdapter.parseAdditionalRoutes("There are no additional IP routes on Wi-Fi."),
            []
        )
        XCTAssertEqual(
            MacOSNetworkAdapter.parseAdditionalRoutes("140.120.0.0 255.255.0.0 140.120.1.254\n"),
            ["140.120.0.0 255.255.0.0 140.120.1.254"]
        )

        let hwPorts = """
        Hardware Port: USB 10/100/1000 LAN
        Device: en5
        Ethernet Address: aa:bb:cc:dd:ee:01

        Hardware Port: Wi-Fi
        Device: en0
        Ethernet Address: aa:bb:cc:dd:ee:02
        """
        XCTAssertEqual(MacOSNetworkAdapter.parseWiFiDeviceName(hwPorts), "en0")
    }

    func testLegacyRecoverySnapshotWithoutDisabledServicesDecodesCleanly() throws {
        // N1: Old v1.0 snapshot JSON without `disabledServices` key must still decode for crash recovery
        let legacyJSON = """
        {
          "schemaVersion": "1.0",
          "transactionID": "tx-old-1",
          "capturedAt": "2026-12-08T08:00:00Z",
          "owner": "TransactionalRecoveryCoordinator",
          "serviceOrder": ["USB LAN", "Wi-Fi"],
          "additionalRoutesByService": {"USB LAN": []},
          "verified": true
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snap = try decoder.decode(RecoverySnapshot.self, from: legacyJSON)
        XCTAssertEqual(snap.transactionID, "tx-old-1")
        XCTAssertEqual(snap.disabledServices, [])
    }

    func testEnableServiceRollbackReDisablesAndFailureEntersSafeMode() async throws {
        // N2: If enabling a previously disabled service fails postcondition, rollback must re-disable it;
        // if re-disabling fails, coordinator must enter Safe Mode.
        let adapter = MockNetworkMutationAdapter(services: ["USB LAN", "Wi-Fi"], disabled: ["Wi-Fi"])
        await adapter.setCorruptPostconditionOnEnable(true)
        await adapter.setFailNextDisable(true)
        let store = InMemoryRecoverySnapshotStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a-en", kind: .enableService, targetService: "Wi-Fi")
        let res = await coordinator.execute(MutationRequest(action: action, authorized: true, dryRun: false))
        XCTAssertEqual(res.outcome, .failed)
        XCTAssertTrue(res.enteredSafeMode)
        let isSafe = await coordinator.isInSafeMode
        XCTAssertTrue(isSafe)
    }

    func testIncompatibleLegacySnapshotJSONThrowsSnapshotCorrupted() async throws {
        // L1: Negative compatibility test — legacy snake_case snapshot must fail loudly as snapshotCorrupted
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("netguard-legacy-compat-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let legacyPayload = """
        {
          "schema_version": "1.0",
          "captured_at": "2026-12-08T08:00:00Z",
          "services": ["USB LAN", "Wi-Fi"],
          "additional_routes": {}
        }
        """
        try legacyPayload.write(to: tempURL, atomically: true, encoding: .utf8)

        let store = FileRecoverySnapshotStore(fileURL: tempURL)
        do {
            _ = try await store.loadPending()
            XCTFail("Expected snapshotCorrupted for incompatible legacy JSON shape")
        } catch let err as NetGuardError {
            if case .snapshotCorrupted = err {
                // Expected
            } else {
                XCTFail("Unexpected NetGuardError: \(err)")
            }
        }
    }

    func testQuarantineCorruptedFileDistinguishesMissingSuccessReadOnlyAndInaccessibleDir() async throws {
        let fm = FileManager.default
        let baseDir = fm.temporaryDirectory.appendingPathComponent("netguard-quarantine-\(UUID().uuidString)")
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: baseDir.path)
            try? fm.removeItem(at: baseDir)
        }

        let snapURL = baseDir.appendingPathComponent(".nchu_network_snapshot.json")
        let store = FileRecoverySnapshotStore(fileURL: snapURL)

        // 1. Truly missing (ENOENT) -> .missing
        let missingRes = await store.quarantineCorruptedFile(timestamp: 100)
        XCTAssertEqual(missingRes, .missing)

        // 2. Writable dir with corrupted file -> .quarantined (moved aside)
        try "{corrupt".write(to: snapURL, atomically: true, encoding: .utf8)
        let okRes = await store.quarantineCorruptedFile(timestamp: 101)
        if case .quarantined(let backupPath) = okRes {
            XCTAssertNotNil(backupPath)
            XCTAssertFalse(fm.fileExists(atPath: snapURL.path))
        } else {
            XCTFail("Expected .quarantined, got \(okRes)")
        }

        // 3. Read-only directory (0o555) -> move & remove both fail -> .failed (file preserved)
        try "{corrupt2".write(to: snapURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: baseDir.path)
        let roRes = await store.quarantineCorruptedFile(timestamp: 102)
        if case .failed = roRes {
            // Expected
        } else {
            XCTFail("Expected .failed in read-only directory, got \(roRes)")
        }

        // 4. Inaccessible directory (0o000 -> EACCES) -> .failed (NOT .missing!) and loadPending throws
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: baseDir.path)
        let eaccesRes = await store.quarantineCorruptedFile(timestamp: 103)
        if case .failed(let detail) = eaccesRes {
            XCTAssertTrue(detail.contains("cannot inspect snapshot"), "Unexpected detail: \(detail)")
        } else {
            XCTFail("Expected .failed on EACCES directory, got \(eaccesRes)")
        }

        do {
            _ = try await store.loadPending()
            XCTFail("Expected loadPending() to throw on EACCES directory")
        } catch let err as NetGuardError {
            if case .snapshotCorrupted = err {
                // Expected
            } else {
                XCTFail("Unexpected NetGuardError: \(err)")
            }
        }
    }

    func testClearPendingFailureAfterVerifiedCommitEngagesSafeModeWithoutRollingBack() async throws {
        actor FailingClearStore: RecoverySnapshotStore {
            var pending: RecoverySnapshot?
            func save(_ snapshot: RecoverySnapshot) async throws { pending = snapshot }
            func loadPending() async throws -> RecoverySnapshot? { pending }
            func clearPending() async throws {
                throw NetGuardError.snapshotCorrupted(path: "simulated-disk-error")
            }
        }

        let adapter = MockNetworkMutationAdapter(services: ["USB LAN", "Wi-Fi"])
        let store = FailingClearStore()
        let coordinator = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)

        let action = NetworkAction(id: "a-commit-clear-fail", kind: .reorderServices, targetService: "Wi-Fi")
        let res = await coordinator.execute(
            MutationRequest(action: action, targetOrder: ["Wi-Fi", "USB LAN"], authorized: true, dryRun: false)
        )
        // Bug #15: Verified mutation stays committed (NOT rolled back), Safe Mode engages because pending snapshot remains
        XCTAssertEqual(res.outcome, .failed)
        XCTAssertTrue(res.enteredSafeMode)
        let currentOrder = try await adapter.currentServiceOrder()
        XCTAssertEqual(currentOrder, ["Wi-Fi", "USB LAN"])
    }
}
