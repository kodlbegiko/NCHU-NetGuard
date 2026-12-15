import Foundation
import NetGuardCore
import RecoveryEngine
import TrafficEngine

struct CLIInterfaceEntry: Codable, Sendable {
    let name: String
    let kind: InterfaceKind
    let countedInPhysicalTotal: Bool
    let rxBytes: UInt64
    let txBytes: UInt64
}

struct CLISnapshotPayload: Codable, Sendable {
    let schemaVersion: String
    let capturedAt: Date
    let physicalRxBytes: UInt64
    let physicalTxBytes: UInt64
    let physicalTotalBytes: UInt64
    let hasPendingRecoverySnapshot: Bool
    let interfaces: [CLIInterfaceEntry]
}

func formatBytes(_ bytes: UInt64) -> String {
    let b = Double(bytes)
    if b >= 1_073_741_824 {
        return String(format: "%.2f GiB", b / 1_073_741_824)
    } else if b >= 1_048_576 {
        return String(format: "%.2f MiB", b / 1_048_576)
    } else if b >= 1024 {
        return String(format: "%.1f KiB", b / 1024)
    } else {
        return "\(bytes) B"
    }
}

func snapshotFileURL() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".nchu_network_snapshot.json")
}

let args = Set(CommandLine.arguments.dropFirst())

if args.contains("--help") || args.contains("-h") {
    print("""
    netguard-cli (NCHU-NetGuard R4.3 Native Swift CLI)

    Usage:
      netguard-cli [--json] [--interfaces] [--check-recovery] [--help]

    Options:
      --json            Output versioned JSON snapshot (schema_version 1.0)
      --interfaces      Show per-interface 64-bit counters and VPN/virtual classification
      --check-recovery  Check whether an unfinished network recovery snapshot exists
      -h, --help        Show this help message
    """)
    exit(0)
}

let samples = SystemInterfaceReader.readAll()
let entries: [CLIInterfaceEntry] = samples.map { s in
    let kind = InterfaceClassifier.classify(s.interfaceName)
    return CLIInterfaceEntry(
        name: s.interfaceName,
        kind: kind,
        countedInPhysicalTotal: kind.isCountedInPhysicalTotal,
        rxBytes: s.rawRxBytes,
        txBytes: s.rawTxBytes
    )
}.sorted { $0.name < $1.name }

var physicalRx: UInt64 = 0
var physicalTx: UInt64 = 0
for e in entries where e.countedInPhysicalTotal {
    physicalRx &+= e.rxBytes
    physicalTx &+= e.txBytes
}

let hasPendingRecovery: Bool = {
    var st = stat()
    if lstat(snapshotFileURL().path, &st) == 0 { return true }
    return errno != ENOENT
}()

if args.contains("--json") {
    let payload = CLISnapshotPayload(
        schemaVersion: NetGuardSchema.interfaceSnapshotCLIVersion,
        capturedAt: Date(),
        physicalRxBytes: physicalRx,
        physicalTxBytes: physicalTx,
        physicalTotalBytes: physicalRx &+ physicalTx,
        hasPendingRecoverySnapshot: hasPendingRecovery,
        interfaces: entries
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    exit(0)
}

if args.contains("--check-recovery") {
    if hasPendingRecovery {
        print("RECOVERY_SNAPSHOT_PRESENT: \(snapshotFileURL().path)")
        exit(2)
    } else {
        print("OK: No pending recovery snapshot.")
        exit(0)
    }
}

print("NCHU-NetGuard R4.3 Native CLI (64-bit NET_RT_IFLIST2)")
print("Physical Totals (VPN/virtual deduplicated): RX \(formatBytes(physicalRx)) | TX \(formatBytes(physicalTx)) | Total \(formatBytes(physicalRx &+ physicalTx))")
print("Pending Recovery Snapshot: \(hasPendingRecovery ? "YES (Safe Mode recommended)" : "None")")

if args.contains("--interfaces") || args.isEmpty {
    print("")
    print("Interface   Kind           Physical   RX           TX")
    print("-------------------------------------------------------------")
    for e in entries where (e.rxBytes > 0 || e.txBytes > 0 || e.countedInPhysicalTotal) {
        let nameCol = e.name.padding(toLength: 11, withPad: " ", startingAt: 0)
        let kindCol = e.kind.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)
        let physCol = (e.countedInPhysicalTotal ? "yes" : "no").padding(toLength: 10, withPad: " ", startingAt: 0)
        let rxCol = formatBytes(e.rxBytes).padding(toLength: 12, withPad: " ", startingAt: 0)
        print("\(nameCol) \(kindCol) \(physCol) \(rxCol) \(formatBytes(e.txBytes))")
    }
}
