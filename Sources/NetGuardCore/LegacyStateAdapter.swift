import Foundation

/// Migration adapter for legacy `~/.nchu_traffic_state.json` produced by v3.x `src/main.swift`.
public struct LegacyTrafficState: Codable, Sendable, Equatable {
    public let date: String
    public let dormIn: Double
    public let dormOut: Double
    public let wifiIn: Double
    public let wifiOut: Double
    public let extIn: Double
    public let extOut: Double
    public let activeInterface: String?
    public let currentIP: String?

    enum CodingKeys: String, CodingKey {
        case date
        case dormIn = "dorm_in"
        case dormOut = "dorm_out"
        case wifiIn = "wifi_in"
        case wifiOut = "wifi_out"
        case extIn = "ext_in"
        case extOut = "ext_out"
        case activeInterface = "active_interface"
        case currentIP = "current_ip"
    }

    public init(
        date: String,
        dormIn: Double = 0,
        dormOut: Double = 0,
        wifiIn: Double = 0,
        wifiOut: Double = 0,
        extIn: Double = 0,
        extOut: Double = 0,
        activeInterface: String? = nil,
        currentIP: String? = nil
    ) {
        self.date = date
        self.dormIn = dormIn
        self.dormOut = dormOut
        self.wifiIn = wifiIn
        self.wifiOut = wifiOut
        self.extIn = extIn
        self.extOut = extOut
        self.activeInterface = activeInterface
        self.currentIP = currentIP
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.date = try c.decode(String.self, forKey: .date)
        self.dormIn = try c.decodeIfPresent(Double.self, forKey: .dormIn) ?? 0
        self.dormOut = try c.decodeIfPresent(Double.self, forKey: .dormOut) ?? 0
        self.wifiIn = try c.decodeIfPresent(Double.self, forKey: .wifiIn) ?? 0
        self.wifiOut = try c.decodeIfPresent(Double.self, forKey: .wifiOut) ?? 0
        self.extIn = try c.decodeIfPresent(Double.self, forKey: .extIn) ?? 0
        self.extOut = try c.decodeIfPresent(Double.self, forKey: .extOut) ?? 0
        self.activeInterface = try c.decodeIfPresent(String.self, forKey: .activeInterface)
        self.currentIP = try c.decodeIfPresent(String.self, forKey: .currentIP)
    }

    /// Converts legacy floating-point byte counters into integer-byte `TrafficSnapshot`s (NG-012).
    public func toSnapshots(capturedAt: Date, monotonicSeconds: Double) -> [TrafficSnapshot] {
        func clampUInt64(_ value: Double) -> UInt64 {
            guard value.isFinite, value > 0 else { return 0 }
            let maxSafe = Double(UInt64.max)
            if value >= maxSafe { return UInt64.max }
            return UInt64(value.rounded(.down))
        }

        return [
            TrafficSnapshot(
                interfaceName: activeInterface ?? "wired-legacy",
                rxBytes: clampUInt64(dormIn),
                txBytes: clampUInt64(dormOut),
                capturedAt: capturedAt,
                monotonicSeconds: monotonicSeconds,
                source: .legacyStateFile,
                freshness: .stale
            ),
            TrafficSnapshot(
                interfaceName: "wifi-legacy",
                rxBytes: clampUInt64(wifiIn),
                txBytes: clampUInt64(wifiOut),
                capturedAt: capturedAt,
                monotonicSeconds: monotonicSeconds,
                source: .legacyStateFile,
                freshness: .stale
            ),
            TrafficSnapshot(
                interfaceName: "external-legacy",
                rxBytes: clampUInt64(extIn),
                txBytes: clampUInt64(extOut),
                capturedAt: capturedAt,
                monotonicSeconds: monotonicSeconds,
                source: .legacyStateFile,
                freshness: .stale
            )
        ]
    }
}
