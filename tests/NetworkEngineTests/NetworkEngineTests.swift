import Foundation
import NetGuardCore
import RecoveryEngine
import XCTest
@testable import NetworkEngine

actor SimpleMockAdapter: NetworkMutationAdapter {
    var services: [String] = ["USB LAN", "Wi-Fi"]
    var disabled: Set<String> = []
    var routes: [String: [String]] = ["USB LAN": [], "Wi-Fi": []]

    func currentServiceOrder() async throws -> [String] { services }
    func currentDisabledServices() async throws -> [String] { Array(disabled).sorted() }
    func currentAdditionalRoutes(service: String) async throws -> [String] { routes[service] ?? [] }
    func reorderServices(_ orderedServices: [String]) async throws { services = orderedServices }
    func setAdditionalRoutes(service: String, routes: [String]) async throws { self.routes[service] = routes }
    func clearAdditionalRoutes(service: String) async throws { self.routes[service] = [] }
    func enableService(_ service: String) async throws { disabled.remove(service) }
    func disableService(_ service: String) async throws { disabled.insert(service) }
}

final class NetworkEngineTests: XCTestCase {

    func testHysteresisPreventsFlappingAndCooldownSuppressesImmediateReswitch() {
        var evaluator = LinkQualityEvaluator(requiredConsecutiveFailures: 3, cooldownSeconds: 180.0)
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)

        let badPrimary = LinkProbeSample(interfaceName: "en5", reachable: false, latencyMs: nil, packetLossRatio: 1.0, sampledAt: t0)
        let healthyFallback = LinkProbeSample(interfaceName: "en0", reachable: true, latencyMs: 18.0, packetLossRatio: 0.0, sampledAt: t0)

        // Probe 1 & 2: must NOT trigger failover yet
        let d1 = evaluator.evaluateFailover(primary: badPrimary, fallback: healthyFallback, at: t0)
        XCTAssertEqual(d1.actionKind, .noOp)
        let d2 = evaluator.evaluateFailover(primary: badPrimary, fallback: healthyFallback, at: t0.addingTimeInterval(5))
        XCTAssertEqual(d2.actionKind, .noOp)

        // Probe 3: triggers failover
        let d3 = evaluator.evaluateFailover(primary: badPrimary, fallback: healthyFallback, at: t0.addingTimeInterval(10))
        XCTAssertEqual(d3.actionKind, .reorderServices)
        XCTAssertTrue(d3.requiresAuthorization)

        // Immediate follow-up within cooldown window must be suppressed
        let d4 = evaluator.evaluateFailover(primary: badPrimary, fallback: healthyFallback, at: t0.addingTimeInterval(30))
        XCTAssertEqual(d4.actionKind, .noOp)
        XCTAssertTrue(d4.reason.contains("cooldown"))
    }

    func testProtectedWorkflowDefersNonEssentialFailoverButNotMandatoryPolicy() async throws {
        let adapter = SimpleMockAdapter()
        let store = InMemoryRecoverySnapshotStore()
        let recovery = TransactionalRecoveryCoordinator(adapter: adapter, snapshotStore: store)
        let evaluator = LinkQualityEvaluator(requiredConsecutiveFailures: 1, cooldownSeconds: 0)
        let orchestrator = NetworkOrchestrator(evaluator: evaluator, recoveryCoordinator: recovery)

        let t0 = Date(timeIntervalSince1970: 1_796_716_800)
        let badPrimary = LinkProbeSample(interfaceName: "en5", reachable: false, latencyMs: nil, packetLossRatio: 1.0, sampledAt: t0)
        let healthyFallback = LinkProbeSample(interfaceName: "en0", reachable: true, latencyMs: 15.0, packetLossRatio: 0.0, sampledAt: t0)

        let activeWorkflow = ProtectedWorkflow(
            id: "wf-codex",
            name: "Codex Session",
            matchKeywords: ["codex"],
            optIn: true,
            expiresAt: t0.addingTimeInterval(3600),
            allowDeferNonEssential: true
        )

        // Non-essential failover is deferred while active workflow is running
        let deferred = await orchestrator.evaluateAndOrchestrateFailover(
            primary: badPrimary,
            fallback: healthyFallback,
            targetServiceOrder: ["Wi-Fi", "USB LAN"],
            protectedWorkflows: [activeWorkflow],
            authorized: true,
            dryRun: false,
            isMandatoryPolicy: false,
            at: t0
        )
        XCTAssertEqual(deferred.deferredByWorkflowID, "wf-codex")
        XCTAssertNil(deferred.transaction)
        let orderAfterDefer = try await adapter.currentServiceOrder()
        XCTAssertEqual(orderAfterDefer, ["USB LAN", "Wi-Fi"])

        // Mandatory policy cannot be overridden by ProtectedWorkflow
        let mandatory = await orchestrator.evaluateAndOrchestrateFailover(
            primary: badPrimary,
            fallback: healthyFallback,
            targetServiceOrder: ["Wi-Fi", "USB LAN"],
            protectedWorkflows: [activeWorkflow],
            authorized: true,
            dryRun: false,
            isMandatoryPolicy: true,
            at: t0.addingTimeInterval(5)
        )
        XCTAssertNil(mandatory.deferredByWorkflowID)
        XCTAssertEqual(mandatory.transaction?.outcome, .succeeded)
        let orderAfterMandatory = try await adapter.currentServiceOrder()
        XCTAssertEqual(orderAfterMandatory, ["Wi-Fi", "USB LAN"])
    }
}
