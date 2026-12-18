import DataStore
import Foundation

/// Used only by the isolated native-bundle installer check, never by a normal launch.
enum NativeInstanceFixture {
    static func run() -> Int32 {
        guard let directory = ProcessInfo.processInfo.environment["NETGUARD_INSTANCE_FIXTURE_HOME"],
              !directory.isEmpty else { return 1 }
        let home = URL(fileURLWithPath: directory, isDirectory: true)
        do {
            let lease = try LocalInstanceLease(fileURL: LocalInstanceLease.fileURL(in: home))
            FileHandle.standardOutput.write(Data("NETGUARD_INSTANCE_FIXTURE_HELD\n".utf8))
            withExtendedLifetime(lease) { _ = readLine() }
            return 0
        } catch LocalInstanceLeaseError.alreadyRunning {
            FileHandle.standardOutput.write(Data("NETGUARD_INSTANCE_FIXTURE_BUSY\n".utf8))
            return 1
        } catch {
            FileHandle.standardError.write(Data("NETGUARD_INSTANCE_FIXTURE_FAILED\n".utf8))
            return 1
        }
    }
}
