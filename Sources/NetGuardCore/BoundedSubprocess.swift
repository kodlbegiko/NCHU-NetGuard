import Foundation

/// Safe subprocess runner with concurrent stdout/stderr reading (no 64 KiB pipe deadlock)
/// and strict timeout watchdog (C2).
public enum BoundedSubprocess {
    public struct Output: Sendable, Equatable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32
    }

    public static func run(
        _ executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 10.0
    ) async throws -> Output {
        try await Task.detached(priority: .utility) {
            try runSync(executablePath, arguments: arguments, timeoutSeconds: timeoutSeconds)
        }.value
    }

    private static func runSync(
        _ executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw NetGuardError.commandFailed(
                executable: executablePath,
                exitCode: -1,
                stderr: error.localizedDescription
            )
        }

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func setTrue() { lock.lock(); value = true; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ d: Data) { lock.lock(); value = d; lock.unlock() }
            func get() -> Data { lock.lock(); defer { lock.unlock() }; return value }
        }

        let effectiveTimeout = max(0.05, timeoutSeconds)
        let timedOut = FlagBox()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut.setTrue()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + effectiveTimeout,
            execute: watchdog
        )

        // Read stdout and stderr concurrently to prevent 64 KiB pipe buffer deadlocks.
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        // Wait with a bounded grace window past timeout so a child/grandchild holding FDs open cannot hang forever
        let waitResult = group.wait(timeout: .now() + effectiveTimeout + 0.5)
        if waitResult == .timedOut {
            timedOut.setTrue()
            if process.isRunning {
                process.terminate()
            }
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        } else {
            process.waitUntilExit()
        }
        watchdog.cancel()

        if timedOut.get() {
            throw NetGuardError.commandFailed(
                executable: executablePath,
                exitCode: -2,
                stderr: "Process timed out after \(timeoutSeconds)s"
            )
        }

        let stdout = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderr = String(data: errBox.get(), encoding: .utf8) ?? ""
        return Output(stdout: stdout, stderr: stderr, exitCode: process.terminationStatus)
    }
}
