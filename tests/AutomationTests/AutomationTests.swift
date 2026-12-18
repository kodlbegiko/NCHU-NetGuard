import Foundation
import NetGuardCore
import PolicyEngine
import PowerGuard
import PredictionEngine
import TrafficEngine
import WorkflowGuard
import XCTest

final class AutomationTests: XCTestCase {

    func testPolicyEvaluatorResolvesPriorityAndDefersToProtectedWorkflow() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_796_716_800) // 08:00 UTC

        let gb: UInt64 = QuotaProfile.bytesPerBinaryGiB
        let quota = QuotaReconciler.reconcile(
            profile: .nchuDormWiredBaseline,
            localRxBytes: 6 * gb, // 85.7% of 7 GiB
            localTxBytes: 1 * gb,
            localFreshness: .fresh,
            provider: nil
        )

        let rules = [
            PolicyRule(id: "r-low", name: "Notify 70%", priority: 10, minQuotaUsageRatio: 0.70, actionKind: .notifyOnly, requiresAuthorization: false),
            PolicyRule(id: "r-high", name: "Failover 85%", priority: 50, minQuotaUsageRatio: 0.85, timeWindow: TimeWindow(startHour: 6, endHour: 23), actionKind: .reorderServices, requiresAuthorization: true, isMandatory: false)
        ]

        let wf = ProtectedWorkflow(id: "wf-1", name: "SSH Build", matchKeywords: ["ssh"], optIn: true)
        let deferred = PolicyEvaluator.evaluate(rules: rules, quotaStatus: quota, activeWorkflows: [wf], at: now, calendar: cal, dryRunOnly: false)
        XCTAssertEqual(deferred.actionKind, .notifyOnly)
        XCTAssertTrue(deferred.reason.contains("deferred"))

        let active = PolicyEvaluator.evaluate(rules: rules, quotaStatus: quota, activeWorkflows: [], at: now, calendar: cal, dryRunOnly: false)
        XCTAssertEqual(active.actionKind, .reorderServices)
        XCTAssertEqual(active.priority, 50)
    }

    func testTrafficPredictorReturnsUnknownWhenSparseAndDetectsSpikes() {
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)
        let sparse = TrafficPredictor.forecastTimeToQuota(
            remainingBytes: 1_000_000_000,
            samples: [ThroughputSample(timestamp: t0, bytesPerSecond: 1_000_000)]
        )
        XCTAssertEqual(sparse.confidence, .unknown)
        XCTAssertNil(sparse.estimatedSecondsToQuota)

        let steadySamples = (0..<12).map { i in
            ThroughputSample(timestamp: t0.addingTimeInterval(Double(i)), bytesPerSecond: 1_000_000.0)
        }
        let forecast = TrafficPredictor.forecastTimeToQuota(remainingBytes: 60_000_000, samples: steadySamples)
        XCTAssertEqual(forecast.confidence, .high)
        XCTAssertEqual(forecast.estimatedSecondsToQuota ?? 0, 60.0, accuracy: 0.5)

        let spike = TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: 10_000_000.0, baselineSamples: steadySamples)
        XCTAssertTrue(spike.isAnomaly)

        // O4: UInt64.max remaining bytes exceeds Double 2^53 precision -> must return .unknown
        let huge = TrafficPredictor.forecastTimeToQuota(remainingBytes: UInt64.max, samples: steadySamples)
        XCTAssertEqual(huge.confidence, .unknown)
        XCTAssertNil(huge.estimatedSecondsToQuota)
    }

    func testWorkflowDetectorMatchesOptInOnlyAndRespectsExpiry() {
        let now = Date(timeIntervalSince1970: 1_796_716_800)
        let procs = [
            ProcessDescriptor(pid: 101, name: "codex", commandLine: "/usr/local/bin/codex"),
            ProcessDescriptor(pid: 202, name: "Safari", commandLine: "/Applications/Safari.app")
        ]
        let workflows = [
            ProtectedWorkflow(id: "wf-active", name: "Codex", matchKeywords: ["codex"], optIn: true, expiresAt: now.addingTimeInterval(600)),
            ProtectedWorkflow(id: "wf-expired", name: "Old", matchKeywords: ["safari"], optIn: true, expiresAt: now.addingTimeInterval(-10)),
            ProtectedWorkflow(id: "wf-off", name: "Disabled", matchKeywords: ["safari"], optIn: false)
        ]

        let match = WorkflowDetector.match(processes: procs, workflows: workflows, at: now)
        XCTAssertEqual(match.activeWorkflows.map(\.id), ["wf-active"])
        XCTAssertEqual(match.protectedPIDs, [101])

        // Bug #11: Word-boundary matching must NOT false-match "code" in CodeSigning/decode or "git" in DigitalColorMeter
        let noisyProcs = [
            ProcessDescriptor(pid: 301, name: "CodeSigningHelper", commandLine: "/System/Library/CoreServices/CodeSigningHelper"),
            ProcessDescriptor(pid: 302, name: "DigitalColorMeter", commandLine: "/System/Applications/Utilities/DigitalColorMeter.app"),
            ProcessDescriptor(pid: 303, name: "ffmpeg", commandLine: "/opt/homebrew/bin/ffmpeg -decode video.mp4")
        ]
        let devWF = [ProtectedWorkflow(id: "wf-dev", name: "Dev", matchKeywords: ["code", "git", "ssh", "codex"], optIn: true)]
        let noFalseMatch = WorkflowDetector.match(processes: noisyProcs, workflows: devWF, at: now)
        XCTAssertTrue(noFalseMatch.activeWorkflows.isEmpty)
        XCTAssertTrue(noFalseMatch.protectedPIDs.isEmpty)

        let realCodeProcs = [
            ProcessDescriptor(pid: 401, name: "Electron", commandLine: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron")
        ]
        let matchedVSCode = WorkflowDetector.match(processes: realCodeProcs, workflows: devWF, at: now)
        XCTAssertEqual(matchedVSCode.activeWorkflows.map(\.id), ["wf-dev"])
    }

    func testPowerGuardDistinguishesClamshellWithExternalDisplay() {
        let clamshellDesktop = PowerEnvironment(isClamshellClosed: true, hasExternalDisplay: true, isDisplayAsleep: false, isSystemAsleep: false)
        XCTAssertEqual(PowerStateCoordinator.evaluate(environment: clamshellDesktop), .clamshellDesktopModeKeepActive)

        let clamshellNoDisplay = PowerEnvironment(isClamshellClosed: true, hasExternalDisplay: false)
        XCTAssertEqual(PowerStateCoordinator.evaluate(environment: clamshellNoDisplay), .recommendPauseBackgroundTraffic)

        let idleWithAudio = PowerEnvironment(idleSeconds: 900, isAudioActive: true)
        XCTAssertEqual(PowerStateCoordinator.evaluate(environment: idleWithAudio), .normal)

        let idleWithoutAudio = PowerEnvironment(idleSeconds: 900, isAudioActive: false)
        XCTAssertEqual(PowerStateCoordinator.evaluate(environment: idleWithoutAudio), .recommendPauseBackgroundTraffic)

        let idleWithoutAudioProtected = PowerEnvironment(idleSeconds: 900, isAudioActive: false)
        XCTAssertEqual(PowerStateCoordinator.evaluate(environment: idleWithoutAudioProtected, hasProtectedWorkflowActive: true), .normal)
    }

    func testPowerGuardAudioAssertionParser() {
        let activeOut = """
        Listed by owning process:
           pid 241(coreaudiod): [0x00001234] 00:05:10 PreventUserIdleSystemSleep named: "com.apple.audio.context.preventuseridlesleep"
        """
        XCTAssertTrue(PowerStateCoordinator.isAudioAssertionActive(pmsetAssertionsOutput: activeOut))

        let passiveOut = """
        Listed by owning process:
           pid 241(coreaudiod): [0x00001234] 00:05:10 BackgroundTask named: "com.apple.audio.idle"
           pid 100(backupd): [0x00005678] 00:01:00 PreventUserIdleSystemSleep named: "Time Machine"
        """
        XCTAssertFalse(PowerStateCoordinator.isAudioAssertionActive(pmsetAssertionsOutput: passiveOut))
    }
}
