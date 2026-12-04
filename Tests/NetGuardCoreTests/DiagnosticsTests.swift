import XCTest
@testable import NetGuardCore

final class DiagnosticsTests: XCTestCase {
    func testPrioritizesStorageAndConnection() {
        let input = DiagnosticInput(connected: false, scope: .unknown, persistenceHealthy: false,
                                    sampleGapCount: 1, providerFresh: false)
        XCTAssertEqual(DiagnosticsEngine.findings(input), [.storageIssue, .connectionUnknown, .scopeUnknown, .incompleteSamples])
    }
    func testProviderOnlyAppliesToDorm() {
        let external = DiagnosticInput(connected: true, scope: .external, persistenceHealthy: true,
                                       sampleGapCount: 0, providerFresh: false)
        XCTAssertEqual(DiagnosticsEngine.findings(external), [.observing])
        let dorm = DiagnosticInput(connected: true, scope: .dorm, persistenceHealthy: true,
                                   sampleGapCount: 0, providerFresh: false)
        XCTAssertEqual(DiagnosticsEngine.findings(dorm), [.providerUnknown])
    }
    func testConnectionAdviceSeparatesDNSFromEchoEvidence() {
        func evaluate(_ loss: Double?, _ dns: ConnectionAdvice.DNS) -> ConnectionAdvice {
            ConnectionAdvice.evaluate(connected: true, probesAllowed: true, running: false,
                                      defaultWiFiRSSI: nil, echoLoss: loss, latency: nil, dns: dns)
        }
        XCTAssertEqual(evaluate(0.5, .unsuccessful), .dnsFailedWithEchoReply)
        XCTAssertEqual(evaluate(1, .replied), .echoMissingWithDNSReply)
        XCTAssertEqual(evaluate(nil, .unsuccessful), .probesInconclusive)
        XCTAssertEqual(evaluate(nil, .replied), .probesInconclusive)
        XCTAssertEqual(evaluate(0, .replied), .probesResponded)
    }
    func testConnectionAdviceRequiresConnectionAndFinishedProbe() {
        XCTAssertEqual(ConnectionAdvice.evaluate(connected: false, probesAllowed: true, running: true,
            defaultWiFiRSSI: -87, echoLoss: nil, latency: nil, dns: .unmeasured), .disconnected)
        XCTAssertEqual(ConnectionAdvice.evaluate(connected: true, probesAllowed: false, running: false,
            defaultWiFiRSSI: -87, echoLoss: nil, latency: nil, dns: .unmeasured), .paused)
        XCTAssertEqual(ConnectionAdvice.evaluate(connected: true, probesAllowed: true, running: true,
            defaultWiFiRSSI: -87, echoLoss: nil, latency: nil, dns: .unmeasured), .running)
        XCTAssertEqual(ConnectionAdvice.evaluate(connected: true, probesAllowed: true, running: false,
            defaultWiFiRSSI: -87, echoLoss: 0, latency: 200, dns: .replied), .weakSignal)
    }
}
