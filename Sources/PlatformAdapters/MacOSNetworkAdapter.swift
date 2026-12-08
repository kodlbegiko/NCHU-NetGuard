import Foundation
import NetGuardCore
import RecoveryEngine

/// Production macOS adapter implementing `NetworkMutationAdapter` via allowlisted
/// `/usr/sbin/networksetup` invocations with strict exit-code verification (NG-003).
public struct MacOSNetworkAdapter: NetworkMutationAdapter {
    private let networksetupPath: String

    public init(networksetupPath: String = "/usr/sbin/networksetup") {
        self.networksetupPath = networksetupPath
    }

    public func currentServiceOrder() async throws -> [String] {
        let out = try runChecked(arguments: ["-listallnetworkservices"])
        return Self.parseServiceList(out)
    }

    public func currentDisabledServices() async throws -> [String] {
        let out = try runChecked(arguments: ["-listallnetworkservices"])
        return Self.parseDisabledServices(out)
    }

    public func currentAdditionalRoutes(service: String) async throws -> [String] {
        let out = try runChecked(arguments: ["-getadditionalroutes", service])
        return Self.parseAdditionalRoutes(out)
    }

    public func reorderServices(_ orderedServices: [String]) async throws {
        guard !orderedServices.isEmpty else {
            throw NetGuardError.invalidStateTransition(from: "current", to: "empty_service_order")
        }
        _ = try runChecked(arguments: ["-ordernetworkservices"] + orderedServices)
    }

    public func setAdditionalRoutes(service: String, routes: [String]) async throws {
        // Each route entry is formatted as "<network> <mask> <gateway>"
        var args = ["-setadditionalroutes", service]
        for entry in routes {
            let tokens = entry.split(separator: " ").map(String.init)
            guard tokens.count == 3 else {
                throw NetGuardError.invalidStateTransition(from: "malformed_route", to: entry)
            }
            args.append(contentsOf: tokens)
        }
        _ = try runChecked(arguments: args)
    }

    public func clearAdditionalRoutes(service: String) async throws {
        _ = try runChecked(arguments: ["-setadditionalroutes", service])
    }

    public func enableService(_ service: String) async throws {
        _ = try runChecked(arguments: ["-setnetworkserviceenabled", service, "on"])
    }

    public func disableService(_ service: String) async throws {
        _ = try runChecked(arguments: ["-setnetworkserviceenabled", service, "off"])
    }

    // MARK: - Deterministic Parsers (unit-testable without host mutation)

    public static func parseServiceList(_ output: String) -> [String] {
        // Preserve disabled services (strip leading `*` marker) so rollback never drops them from service order (P0-6)
        output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("An asterisk") }
            .map { $0.hasPrefix("*") ? String($0.dropFirst()).trimmingCharacters(in: .whitespaces) : $0 }
            .filter { !$0.isEmpty }
    }

    public static func parseDisabledServices(_ output: String) -> [String] {
        output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("*") }
            .map { String($0.dropFirst()).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public static func parseAdditionalRoutes(_ output: String) -> [String] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased().contains("there are no additional ip routes") {
            return []
        }
        return trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Checked Command Execution

    private func runChecked(arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: networksetupPath)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw NetGuardError.commandFailed(
                executable: networksetupPath,
                exitCode: -1,
                stderr: error.localizedDescription
            )
        }

        // Read pipes BEFORE waitUntilExit to avoid 64 KiB pipe buffer deadlock (P1-12)
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw NetGuardError.commandFailed(
                executable: networksetupPath,
                exitCode: process.terminationStatus,
                stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return stdout
    }
}
