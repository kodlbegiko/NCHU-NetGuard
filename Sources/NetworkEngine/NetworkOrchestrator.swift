import Foundation
import NetGuardCore
import RecoveryEngine

public struct OrchestrationOutcome: Sendable, Equatable {
    public let decision: PolicyDecision
    public let transaction: TransactionResult?
    public let deferredByWorkflowID: String?
}

/// Coordinates network quality decisions, protected workflow deferral, and transactional execution.
public actor NetworkOrchestrator {
    private var evaluator: LinkQualityEvaluator
    private let recoveryCoordinator: TransactionalRecoveryCoordinator

    public init(
        evaluator: LinkQualityEvaluator = LinkQualityEvaluator(),
        recoveryCoordinator: TransactionalRecoveryCoordinator
    ) {
        self.evaluator = evaluator
        self.recoveryCoordinator = recoveryCoordinator
    }

    public func evaluateAndOrchestrateFailover(
        primary: LinkProbeSample,
        fallback: LinkProbeSample,
        targetServiceOrder: [String],
        protectedWorkflows: [ProtectedWorkflow],
        authorized: Bool,
        dryRun: Bool = true,
        isMandatoryPolicy: Bool = false,
        at now: Date = Date()
    ) async -> OrchestrationOutcome {
        let decision = evaluator.evaluateFailover(primary: primary, fallback: fallback, at: now)

        guard decision.actionKind == .reorderServices else {
            return OrchestrationOutcome(decision: decision, transaction: nil, deferredByWorkflowID: nil)
        }

        // Protected workflow defers non-essential disruptions, but cannot override mandatory policy.
        if !isMandatoryPolicy,
           let activeWorkflow = protectedWorkflows.first(where: { $0.isActive(at: now) && $0.allowDeferNonEssential }) {
            let deferredDecision = PolicyDecision(
                id: decision.id,
                decidedAt: now,
                severity: .warning,
                actionKind: .notifyOnly,
                reason: "Deferred non-essential failover while protected workflow '\(activeWorkflow.name)' is active",
                priority: decision.priority,
                requiresAuthorization: false,
                dryRunOnly: true
            )
            return OrchestrationOutcome(
                decision: deferredDecision,
                transaction: nil,
                deferredByWorkflowID: activeWorkflow.id
            )
        }

        let action = NetworkAction(
            id: decision.id,
            kind: .reorderServices,
            targetService: targetServiceOrder.first,
            preconditions: ["fallback_reachable"],
            postconditions: ["service_order_matches_target"]
        )
        let request = MutationRequest(
            transactionID: decision.id,
            action: action,
            targetOrder: targetServiceOrder,
            authorized: authorized,
            dryRun: dryRun
        )
        let txResult = await recoveryCoordinator.execute(request)
        return OrchestrationOutcome(decision: decision, transaction: txResult, deferredByWorkflowID: nil)
    }
}
