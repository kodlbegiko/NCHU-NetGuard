import Foundation
@preconcurrency import CoreWLAN

/// Local association events only; never changes network settings or sends traffic.
final class WiFiLinkMonitor: NSObject, CWEventDelegate {
    private let client = CWWiFiClient()
    private let changed: @Sendable (String?) -> Void
    private static let evidenceQueue = DispatchQueue(label: "tw.edu.nchu.netguard.wifi-evidence", qos: .utility)

    init(changed: @escaping @Sendable (String?) -> Void) {
        self.changed = changed
        super.init()
    }

    func start() {
        client.delegate = self
        // The expiring local evidence check still runs when registration or delivery is unavailable.
        for event: CWEventType in [.ssidDidChange, .bssidDidChange, .linkDidChange] {
            try? client.startMonitoringEvent(with: event)
        }
    }

    deinit { try? client.stopMonitoringAllEvents() }

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { changed(interfaceName) }
    func bssidDidChangeForWiFiInterface(withName interfaceName: String) { changed(interfaceName) }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { changed(interfaceName) }
    func clientConnectionInterrupted() { changed(nil) }
    func clientConnectionInvalidated() { changed(nil) }

    static func identifier(for interface: String) async -> String? {
        await withCheckedContinuation { continuation in
            evidenceQueue.async {
                let reported = CWWiFiClient.shared().interface(withName: interface)?.bssid()
                let identifier = reported?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                // Ignore redacted/empty or placeholder access-point identifiers.
                let usable = identifier?.range(of: #"^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$"#, options: .regularExpression) != nil
                continuation.resume(returning: usable && identifier != "00:00:00:00:00:00" ? identifier : nil)
            }
        }
    }
}
