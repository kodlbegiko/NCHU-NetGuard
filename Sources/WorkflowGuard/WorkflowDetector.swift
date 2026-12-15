import Foundation
import NetGuardCore

public struct ProcessDescriptor: Codable, Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let commandLine: String

    public init(pid: Int32, name: String, commandLine: String) {
        self.pid = pid
        self.name = name
        self.commandLine = commandLine
    }
}

public struct WorkflowMatchResult: Sendable, Equatable {
    public let activeWorkflows: [ProtectedWorkflow]
    public let protectedPIDs: Set<Int32>
}

/// Evaluates running processes against opt-in `ProtectedWorkflow` definitions.
/// Guarded tasks are never automatically terminated (ROADMAP R4.4).
public enum WorkflowDetector {
    public static func match(
        processes: [ProcessDescriptor],
        workflows: [ProtectedWorkflow],
        at now: Date
    ) -> WorkflowMatchResult {
        var matchedWorkflows: [ProtectedWorkflow] = []
        var protectedPIDs: Set<Int32> = []

        for wf in workflows where wf.isActive(at: now) {
            let loweredKeywords = wf.matchKeywords.map { $0.lowercased() }.filter { !$0.isEmpty }
            var foundAny = false
            for proc in processes {
                // Tokenize on non-alphanumeric separators so "code" matches "/bin/code" / "Visual Studio Code"
                // and "git" matches "/usr/bin/git", without false-matching "decode"/"encode"/"digital"/"CodeSigning".
                let rawHaystack = "\(proc.name) \(proc.commandLine)".lowercased()
                let tokens = Set(rawHaystack.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
                if loweredKeywords.contains(where: { kw in
                    if kw.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil {
                        return rawHaystack.contains(kw)
                    }
                    return tokens.contains(kw)
                }) {
                    protectedPIDs.insert(proc.pid)
                    foundAny = true
                }
            }
            if foundAny {
                matchedWorkflows.append(wf)
            }
        }

        return WorkflowMatchResult(activeWorkflows: matchedWorkflows, protectedPIDs: protectedPIDs)
    }
}
