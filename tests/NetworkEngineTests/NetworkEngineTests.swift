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

    func testNetworkClassifierDistinguishesConfirmedInferredAndNonCampus10x() {
        // Confirmed NCHU dorm wired (140.120 + NCHU DNS)
        let dormConfirmed = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en5",
                isWifiInterface: false,
                ipv4: "140.120.1.50",
                gateway: "140.120.1.254",
                dnsServers: ["140.120.1.2"],
                dnsSearchDomains: ["nchu.edu.tw"]
            )
        )
        XCTAssertEqual(dormConfirmed.scope, .dormWired)
        XCTAssertEqual(dormConfirmed.confidence, .confirmed)

        // Confirmed campus Wi-Fi via SSID
        let wifiSSID = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en0",
                isWifiInterface: true,
                ipv4: "10.10.5.22",
                dnsServers: ["1.1.1.1"],
                wifiSSID: "NCHU-WiFi"
            )
        )
        XCTAssertEqual(wifiSSID.scope, .campusWifi)
        XCTAssertEqual(wifiSSID.confidence, .confirmed)

        // Café / corporate 10.10.x Wi-Fi with non-NCHU DNS and no campus SSID must NOT be misclassified as campusWifi
        let cafeWifi = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en0",
                isWifiInterface: true,
                ipv4: "10.10.0.42",
                dnsServers: ["10.10.0.1"],
                wifiSSID: "CoffeeShop-5G"
            )
        )
        XCTAssertEqual(cafeWifi.scope, .externalUnmetered)
        XCTAssertEqual(cafeWifi.confidence, .confirmed)

        // No IPv4 -> unclassified
        let noIP = NetworkClassifier.classify(
            InterfaceIdentityInput(interfaceName: "en5", isWifiInterface: false, ipv4: nil)
        )
        XCTAssertEqual(noIP.scope, .unclassified)
        XCTAssertEqual(noIP.confidence, .unknown)
    }

    func testPingOutputParserAndFallbackQualityGate() {
        let healthyOut = """
        3 packets transmitted, 3 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = 8.1/10.5/13.2/1.9 ms
        """
        let healthyMetrics = PingOutputParser.parse(healthyOut)
        XCTAssertEqual(healthyMetrics.averageLatencyMs ?? 0, 10.5, accuracy: 0.01)
        XCTAssertEqual(healthyMetrics.jitterMs ?? 0, 1.9, accuracy: 0.01)
        XCTAssertEqual(healthyMetrics.packetLossPercent ?? -1, 0.0, accuracy: 0.01)
        XCTAssertTrue(PingOutputParser.evaluateFallbackHealth(interfaceName: "en0", exitCode: 0, metrics: healthyMetrics).healthy)

        // 1 of 3 packets dropped (33.3% > 25%) -> blocked
        let lossOut = """
        3 packets transmitted, 2 packets received, 33.3% packet loss
        round-trip min/avg/max/stddev = 9.0/12.0/15.0/2.0 ms
        """
        XCTAssertFalse(PingOutputParser.evaluateFallbackHealth(interfaceName: "en0", exitCode: 0, metrics: PingOutputParser.parse(lossOut)).healthy)

        // High latency (320 ms > 250 ms) -> blocked
        let slowOut = """
        3 packets transmitted, 3 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = 300.0/320.0/350.0/10.0 ms
        """
        XCTAssertFalse(PingOutputParser.evaluateFallbackHealth(interfaceName: "en0", exitCode: 0, metrics: PingOutputParser.parse(slowOut)).healthy)

        // Missing RTT stats -> blocked
        let missingOut = "3 packets transmitted, 3 packets received, 0.0% packet loss\n"
        XCTAssertFalse(PingOutputParser.evaluateFallbackHealth(interfaceName: "en0", exitCode: 0, metrics: PingOutputParser.parse(missingOut)).healthy)

        // Non-zero exit code -> blocked
        XCTAssertFalse(PingOutputParser.evaluateFallbackHealth(interfaceName: "en0", exitCode: 2, metrics: healthyMetrics).healthy)
    }

    func testRoamingSSIDRequiresNCHUNetworkEvidence() {
        // eduroam at another university (10.x + non-NCHU DNS) must NOT be confirmed as NCHU campus Wi-Fi
        let otherUniversityEduroam = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en0",
                isWifiInterface: true,
                ipv4: "10.1.2.3",
                dnsServers: ["140.112.254.4"],
                wifiSSID: "eduroam"
            )
        )
        XCTAssertEqual(otherUniversityEduroam.scope, .unclassified)
        XCTAssertEqual(otherUniversityEduroam.confidence, .unknown)

        // TANetRoaming without NCHU DNS/gateway/subnet -> unclassified
        let uncorroboratedTANet = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en0",
                isWifiInterface: true,
                ipv4: "10.10.5.6",
                dnsServers: ["8.8.8.8"],
                wifiSSID: "TANetRoaming"
            )
        )
        XCTAssertEqual(uncorroboratedTANet.scope, .unclassified)
        XCTAssertEqual(uncorroboratedTANet.confidence, .unknown)

        // eduroam corroborated by NCHU DNS / search domain -> confirmed campusWifi
        let nchuEduroam = NetworkClassifier.classify(
            InterfaceIdentityInput(
                interfaceName: "en0",
                isWifiInterface: true,
                ipv4: "10.10.5.6",
                dnsServers: ["140.120.1.2"],
                dnsSearchDomains: ["nchu.edu.tw"],
                wifiSSID: "eduroam"
            )
        )
        XCTAssertEqual(nchuEduroam.scope, .campusWifi)
        XCTAssertEqual(nchuEduroam.confidence, .confirmed)
    }
}
