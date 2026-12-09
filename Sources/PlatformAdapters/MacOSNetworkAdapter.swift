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
        let out = try await runChecked(arguments: ["-listallnetworkservices"])
        return Self.parseServiceList(out)
    }

    public func currentDisabledServices() async throws -> [String] {
        let out = try await runChecked(arguments: ["-listallnetworkservices"])
        return Self.parseDisabledServices(out)
    }

    public func currentAdditionalRoutes(service: String) async throws -> [String] {
        let out = try await runChecked(arguments: ["-getadditionalroutes", service])
        return Self.parseAdditionalRoutes(out)
    }

    public func discoverWiFiDeviceName() async throws -> String? {
        let out = try await runChecked(arguments: ["-listallhardwareports"])
        return Self.parseWiFiDeviceName(out)
    }

    public static func parseWiFiDeviceName(_ output: String) -> String? {
        var sawWiFiPort = false
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Hardware Port:") {
                let port = line.replacingOccurrences(of: "Hardware Port:", with: "").trimmingCharacters(in: .whitespaces)
                sawWiFiPort = (port == "Wi-Fi" || port == "AirPort")
            } else if sawWiFiPort && line.hasPrefix("Device:") {
                let dev = line.replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
                return dev.isEmpty ? nil : dev
            } else if line.isEmpty {
                sawWiFiPort = false
            }
        }
        return nil
    }

    public func reorderServices(_ orderedServices: [String]) async throws {
        guard !orderedServices.isEmpty else {
            throw NetGuardError.invalidStateTransition(from: "current", to: "empty_service_order")
        }
        _ = try await runChecked(arguments: ["-ordernetworkservices"] + orderedServices)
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
        _ = try await runChecked(arguments: args)
    }

    public func clearAdditionalRoutes(service: String) async throws {
        _ = try await runChecked(arguments: ["-setadditionalroutes", service])
    }

    public func enableService(_ service: String) async throws {
        _ = try await runChecked(arguments: ["-setnetworkserviceenabled", service, "on"])
    }

    public func disableService(_ service: String) async throws {
        _ = try await runChecked(arguments: ["-setnetworkserviceenabled", service, "off"])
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

    // MARK: - Checked Command Execution with Timeout (C2)

    private func runChecked(arguments: [String], timeoutSeconds: TimeInterval = 15.0) async throws -> String {
        let result = try await BoundedSubprocess.run(
            networksetupPath,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds
        )
        guard result.exitCode == 0 else {
            throw NetGuardError.commandFailed(
                executable: networksetupPath,
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.stdout
    }
}
