import Foundation
import NetGuardCore

/// Concrete allowlisted mutation request executed by `TransactionalRecoveryCoordinator`.
public struct MutationRequest: Sendable, Equatable {
    public let transactionID: String
    public let action: NetworkAction
    public let targetOrder: [String]?
    public let routesToApply: [String]?
    public let authorized: Bool
    public let dryRun: Bool

    public init(
        transactionID: String = UUID().uuidString,
        action: NetworkAction,
        targetOrder: [String]? = nil,
        routesToApply: [String]? = nil,
        authorized: Bool = false,
        dryRun: Bool = true
    ) {
        self.transactionID = transactionID
        self.action = action
        self.targetOrder = targetOrder
        self.routesToApply = routesToApply
        self.authorized = authorized
        self.dryRun = dryRun
    }
}

public struct TransactionResult: Sendable, Equatable {
    public let outcome: EventOutcome
    public let snapshot: RecoverySnapshot?
    public let event: EventRecord
    public let enteredSafeMode: Bool
}

/// Actor-serialized network mutation & recovery coordinator (ROADMAP §6).
/// Guarantees:
/// 1. Only one mutation runs at a time (serialized by Swift actor isolation).
/// 2. Pre-action snapshot is persisted before any mutation.
/// 3. Postconditions are verified; failures trigger automatic rollback.
/// 4. Rollback failure or crash residue engages Safe Mode (blocking further mutations).
public actor TransactionalRecoveryCoordinator {
    private let adapter: any NetworkMutationAdapter
    private let snapshotStore: any RecoverySnapshotStore
    private let nowProvider: @Sendable () -> Date

    public private(set) var isInSafeMode: Bool = false
    public private(set) var eventLog: [EventRecord] = []
    private var isTransactionInFlight: Bool = false

    public init(
        adapter: any NetworkMutationAdapter,
        snapshotStore: any RecoverySnapshotStore,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.adapter = adapter
        self.snapshotStore = snapshotStore
        self.nowProvider = nowProvider
    }

    /// Checks whether a previous process crashed mid-transaction. If so, enters Safe Mode
    /// and returns the pending snapshot so the caller or user can trigger `recoverFromPendingSnapshot()`.
    public func checkForCrashRecovery() async throws -> RecoverySnapshot? {
        guard !isTransactionInFlight else { return nil }
        isTransactionInFlight = true
        defer { isTransactionInFlight = false }
        do {
            if let pending = try await snapshotStore.loadPending() {
                isInSafeMode = true
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: nowProvider(),
                    category: .recovery,
                    reason: "Detected unfinished transaction \(pending.transactionID); entered Safe Mode",
                    outcome: .unknown,
                    metadata: ["transactionID": pending.transactionID]
                )
                eventLog.append(evt)
                return pending
            }
            return nil
        } catch {
            // N4: Engage Safe Mode inside coordinator as well when snapshot is corrupted
            isInSafeMode = true
            throw error
        }
    }

    /// Explicitly restores the pending snapshot from disk and exits Safe Mode on verified recovery.
    public func recoverFromPendingSnapshot() async throws -> TransactionResult {
        if isTransactionInFlight {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Deferred crash recovery: another transaction is in flight",
                outcome: .deferred
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .deferred, snapshot: nil, event: evt, enteredSafeMode: isInSafeMode)
        }
        isTransactionInFlight = true
        defer { isTransactionInFlight = false }

        guard let pending = try await snapshotStore.loadPending() else {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "No pending snapshot to recover",
                outcome: .observed
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .observed, snapshot: nil, event: evt, enteredSafeMode: isInSafeMode)
        }

        do {
            try await applyRollback(from: pending)
            try await verifyRollback(against: pending)
            try await snapshotStore.clearPending()
            isInSafeMode = false
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Recovered network state from snapshot \(pending.transactionID)",
                outcome: .rolledBack,
                metadata: ["transactionID": pending.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .rolledBack, snapshot: pending, event: evt, enteredSafeMode: false)
        } catch {
            isInSafeMode = true
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Crash recovery rollback failed: \(error)",
                outcome: .failed,
                metadata: ["transactionID": pending.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .failed, snapshot: pending, event: evt, enteredSafeMode: true)
        }
    }

    @discardableResult
    public func exitSafeModeManually() -> Bool {
        guard !isTransactionInFlight else { return false }
        isInSafeMode = false
        eventLog.append(
            EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Safe Mode cleared manually by user",
                outcome: .observed
            )
        )
        return true
    }

    public func execute(_ request: MutationRequest) async -> TransactionResult {
        let now = nowProvider()

        // Guard against actor reentrancy across suspension points (P0-7)
        if isTransactionInFlight {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: now,
                category: .recovery,
                reason: "Deferred action \(request.action.kind.rawValue): another transaction is in flight",
                outcome: .deferred,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .deferred, snapshot: nil, event: evt, enteredSafeMode: isInSafeMode)
        }
        isTransactionInFlight = true
        defer { isTransactionInFlight = false }

        if isInSafeMode {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: now,
                category: .recovery,
                reason: "Blocked action \(request.action.kind.rawValue): Safe Mode is active",
                outcome: .deferred,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .deferred, snapshot: nil, event: evt, enteredSafeMode: true)
        }

        if request.action.kind == .noOp || request.action.kind == .notifyOnly {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: now,
                category: .network,
                reason: "Non-mutating action \(request.action.kind.rawValue) observed",
                outcome: .observed,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .observed, snapshot: nil, event: evt, enteredSafeMode: false)
        }

        if request.dryRun {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: now,
                category: .network,
                reason: "Dry-run only for \(request.action.kind.rawValue); no system state modified",
                outcome: .observed,
                metadata: ["transactionID": request.transactionID, "dryRun": "true"]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .observed, snapshot: nil, event: evt, enteredSafeMode: false)
        }

        guard request.authorized else {
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: now,
                category: .security,
                reason: "Rejected unauthorized mutation \(request.action.kind.rawValue)",
                outcome: .failed,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .failed, snapshot: nil, event: evt, enteredSafeMode: false)
        }

        // 1. Capture & persist pre-action snapshot before mutating anything.
        let snapshot: RecoverySnapshot
        do {
            snapshot = try await captureSnapshot(transactionID: request.transactionID, targetService: request.action.targetService)
            try await snapshotStore.save(snapshot)
        } catch {
            isInSafeMode = true
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Pre-action snapshot failed; entered Safe Mode: \(error)",
                outcome: .failed,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .failed, snapshot: nil, event: evt, enteredSafeMode: true)
        }

        // 2. Apply allowlisted mutation & verify postconditions.
        do {
            try await applyAction(request)
            try await verifyPostconditions(request)
        } catch {
            // 3. Automatic transactional rollback on failure or postcondition mismatch.
            do {
                try await applyRollback(from: snapshot)
                try await verifyRollback(against: snapshot)
                try await snapshotStore.clearPending()
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: nowProvider(),
                    category: .recovery,
                    reason: "Action \(request.action.kind.rawValue) failed (\(error)); rolled back and verified cleanly",
                    outcome: .rolledBack,
                    metadata: ["transactionID": request.transactionID]
                )
                eventLog.append(evt)
                return TransactionResult(outcome: .rolledBack, snapshot: snapshot, event: evt, enteredSafeMode: false)
            } catch let rollbackError {
                isInSafeMode = true
                let evt = EventRecord(
                    id: UUID().uuidString,
                    timestamp: nowProvider(),
                    category: .recovery,
                    reason: "Action failed AND rollback failed (\(rollbackError)); entered Safe Mode",
                    outcome: .failed,
                    metadata: ["transactionID": request.transactionID]
                )
                eventLog.append(evt)
                return TransactionResult(outcome: .failed, snapshot: snapshot, event: evt, enteredSafeMode: true)
            }
        }

        // 4. Commit verified: clear pending snapshot separately so clear failure engages Safe Mode without rolling back a verified action (Bug #15)
        do {
            try await snapshotStore.clearPending()
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .network,
                reason: "Action \(request.action.kind.rawValue) committed and verified",
                outcome: .succeeded,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .succeeded, snapshot: snapshot, event: evt, enteredSafeMode: false)
        } catch let clearError {
            isInSafeMode = true
            let evt = EventRecord(
                id: UUID().uuidString,
                timestamp: nowProvider(),
                category: .recovery,
                reason: "Action \(request.action.kind.rawValue) succeeded, but clearing pending snapshot failed (\(clearError)); entered Safe Mode",
                outcome: .failed,
                metadata: ["transactionID": request.transactionID]
            )
            eventLog.append(evt)
            return TransactionResult(outcome: .failed, snapshot: snapshot, event: evt, enteredSafeMode: true)
        }
    }

    // MARK: - Private helpers

    private func captureSnapshot(transactionID: String, targetService: String?) async throws -> RecoverySnapshot {
        let services = try await adapter.currentServiceOrder()
        let disabled = try await adapter.currentDisabledServices()
        var routesMap: [String: [String]] = [:]
        var servicesToInspect = Set(services)
        if let targetService, !targetService.isEmpty {
            servicesToInspect.insert(targetService)
        }
        for svc in servicesToInspect.sorted() {
            routesMap[svc] = try await adapter.currentAdditionalRoutes(service: svc)
        }
        return RecoverySnapshot(
            transactionID: transactionID,
            capturedAt: nowProvider(),
            owner: "TransactionalRecoveryCoordinator",
            serviceOrder: services,
            additionalRoutesByService: routesMap,
            disabledServices: disabled,
            verified: true
        )
    }

    private func applyAction(_ request: MutationRequest) async throws {
        switch request.action.kind {
        case .noOp, .notifyOnly:
            return
        case .reorderServices:
            guard let order = request.targetOrder, !order.isEmpty else {
                throw NetGuardError.invalidStateTransition(from: "current", to: "empty_service_order")
            }
            try await adapter.reorderServices(order)
        case .setAdditionalRoutes:
            guard let svc = request.action.targetService, !svc.isEmpty else {
                throw NetGuardError.invalidStateTransition(from: "none", to: "missing_target_service")
            }
            try await adapter.setAdditionalRoutes(service: svc, routes: request.routesToApply ?? [])
        case .clearAdditionalRoutes:
            guard let svc = request.action.targetService, !svc.isEmpty else {
                throw NetGuardError.invalidStateTransition(from: "none", to: "missing_target_service")
            }
            try await adapter.clearAdditionalRoutes(service: svc)
        case .enableService:
            guard let svc = request.action.targetService, !svc.isEmpty else {
                throw NetGuardError.invalidStateTransition(from: "none", to: "missing_target_service")
            }
            try await adapter.enableService(svc)
        case .rollbackSnapshot:
            if let pending = try await snapshotStore.loadPending() {
                try await applyRollback(from: pending)
            }
        }
    }

    private func verifyPostconditions(_ request: MutationRequest) async throws {
        switch request.action.kind {
        case .reorderServices:
            guard let expected = request.targetOrder else { return }
            let actual = try await adapter.currentServiceOrder()
            guard actual == expected else {
                throw NetGuardError.invalidStateTransition(
                    from: actual.joined(separator: ","),
                    to: expected.joined(separator: ",")
                )
            }
        case .setAdditionalRoutes:
            guard let svc = request.action.targetService else { return }
            let actual = try await adapter.currentAdditionalRoutes(service: svc)
            let expected = request.routesToApply ?? []
            guard actual == expected else {
                throw NetGuardError.invalidStateTransition(from: "routes_mismatch", to: svc)
            }
        case .clearAdditionalRoutes:
            guard let svc = request.action.targetService else { return }
            let actual = try await adapter.currentAdditionalRoutes(service: svc)
            guard actual.isEmpty else {
                throw NetGuardError.invalidStateTransition(from: "routes_not_cleared", to: svc)
            }
        case .enableService:
            guard let svc = request.action.targetService else { return }
            let stillDisabled = try await adapter.currentDisabledServices()
            guard !stillDisabled.contains(svc) else {
                throw NetGuardError.invalidStateTransition(from: "service_still_disabled", to: svc)
            }
        case .noOp, .notifyOnly, .rollbackSnapshot:
            return
        }
    }

    private func applyRollback(from snapshot: RecoverySnapshot) async throws {
        if !snapshot.serviceOrder.isEmpty {
            try await adapter.reorderServices(snapshot.serviceOrder)
        }
        for (service, routes) in snapshot.additionalRoutesByService.sorted(by: { $0.key < $1.key }) {
            let currentRoutes = try? await adapter.currentAdditionalRoutes(service: service)
            if currentRoutes == routes { continue }
            if routes.isEmpty {
                try await adapter.clearAdditionalRoutes(service: service)
            } else {
                try await adapter.setAdditionalRoutes(service: service, routes: routes)
            }
        }
        // Restore previously disabled services so `enableService` rollback never leaves unrelated services enabled (R4)
        for disabledSvc in snapshot.disabledServices {
            try await adapter.disableService(disabledSvc)
        }
    }

    private func verifyRollback(against snapshot: RecoverySnapshot) async throws {
        if !snapshot.serviceOrder.isEmpty {
            let actualOrder = try await adapter.currentServiceOrder()
            guard actualOrder == snapshot.serviceOrder else {
                throw NetGuardError.invalidStateTransition(from: "rollback_order_mismatch", to: snapshot.serviceOrder.joined(separator: ","))
            }
        }
        if !snapshot.disabledServices.isEmpty {
            let actualDisabled = Set(try await adapter.currentDisabledServices())
            for svc in snapshot.disabledServices {
                guard actualDisabled.contains(svc) else {
                    throw NetGuardError.invalidStateTransition(from: "rollback_service_not_re_disabled", to: svc)
                }
            }
        }
    }
}
