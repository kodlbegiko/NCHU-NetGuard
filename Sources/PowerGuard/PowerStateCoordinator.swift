import Foundation
import NetGuardCore

public struct PowerEnvironment: Codable, Sendable, Equatable {
    public let isClamshellClosed: Bool
    public let hasExternalDisplay: Bool
    public let isDisplayAsleep: Bool
    public let isSystemAsleep: Bool
    public let idleSeconds: Double
    public let isAudioActive: Bool

    public init(
        isClamshellClosed: Bool = false,
        hasExternalDisplay: Bool = false,
        isDisplayAsleep: Bool = false,
        isSystemAsleep: Bool = false,
        idleSeconds: Double = 0,
        isAudioActive: Bool = false
    ) {
        self.isClamshellClosed = isClamshellClosed
        self.hasExternalDisplay = hasExternalDisplay
        self.isDisplayAsleep = isDisplayAsleep
        self.isSystemAsleep = isSystemAsleep
        self.idleSeconds = max(0, idleSeconds)
        self.isAudioActive = isAudioActive
    }
}

public enum PowerGuardRecommendation: String, Codable, Sendable, Equatable {
    case normal
    case clamshellDesktopModeKeepActive
    case recommendPauseBackgroundTraffic
    case resumeSafely
}

/// Distinguishes clamshell+external display, system sleep, display sleep, and user idle.
/// Recommends actions instead of performing unsolicited media/process termination (ROADMAP §4 & §6).
public enum PowerStateCoordinator {
    public static func evaluate(
        environment: PowerEnvironment,
        idleThresholdSeconds: Double = 600.0,
        hasProtectedWorkflowActive: Bool = false
    ) -> PowerGuardRecommendation {
        // Clamshell closed with external monitor = desktop mode; never treat as unattended sleep!
        if environment.isClamshellClosed && environment.hasExternalDisplay && !environment.isSystemAsleep {
            return .clamshellDesktopModeKeepActive
        }

        if hasProtectedWorkflowActive {
            return .normal
        }

        if environment.isSystemAsleep || environment.isDisplayAsleep || (environment.isClamshellClosed && !environment.hasExternalDisplay) {
            return .recommendPauseBackgroundTraffic
        }

        // Idle without active audio suggests unattended machine; active audio means user is listening/in a call (C5)
        if environment.idleSeconds >= idleThresholdSeconds && !environment.isAudioActive {
            return .recommendPauseBackgroundTraffic
        }

        return .normal
    }

    /// Parses `pmset -g assertions` output and returns `true` only when an audio daemon holds an active
    /// `PreventUserIdleSystemSleep` or `PreventUserIdleDisplaySleep` assertion (N3).
    public static func isAudioAssertionActive(pmsetAssertionsOutput: String) -> Bool {
        pmsetAssertionsOutput.components(separatedBy: .newlines).contains { line in
            let l = line.lowercased()
            let holdsSleepAssertion = l.contains("preventuseridle")
            let isAudioProcess = l.contains("coreaudiod") || l.contains("audio")
            return holdsSleepAssertion && isAudioProcess
        }
    }
}
