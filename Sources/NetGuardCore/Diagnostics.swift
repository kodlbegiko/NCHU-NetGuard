import Foundation

public struct DiagnosticInput: Equatable, Sendable {
    public let connected: Bool
    public let scope: NetworkScope
    public let persistenceHealthy: Bool
    public let sampleGapCount: Int
    public let providerFresh: Bool
    public init(connected: Bool, scope: NetworkScope, persistenceHealthy: Bool,
                sampleGapCount: Int, providerFresh: Bool) {
        self.connected = connected
        self.scope = scope
        self.persistenceHealthy = persistenceHealthy
        self.sampleGapCount = sampleGapCount
        self.providerFresh = providerFresh
    }
}
public enum DiagnosticFinding: String, Codable, Sendable {
    case storageIssue, connectionUnknown, scopeUnknown, incompleteSamples, providerUnknown, observing
    public var summary: String {
        switch self {
        case .storageIssue: return "本機紀錄需檢查；原始資料不會被強制覆寫。"
        case .connectionUnknown: return "連線尚未確認；請檢查 macOS 網路設定。"
        case .scopeUnknown: return "網路歸屬未確認，暫不判定剩餘配額。"
        case .incompleteSamples: return "部分流量未能完整採樣，目前數值僅供估計。"
        case .providerUnknown: return "校方資料尚未確認；可開啟官方頁面核對。"
        case .observing: return "本機監控中；不代表校方配額或網路安全已確認。"
        }
    }
}
public enum DiagnosticsEngine {
    /// Ordered by actionable urgency; no mutations, no claims of safety.
    public static func findings(_ input: DiagnosticInput) -> [DiagnosticFinding] {
        var result: [DiagnosticFinding] = []
        if !input.persistenceHealthy { result.append(.storageIssue) }
        if !input.connected { result.append(.connectionUnknown) }
        if input.scope == .unknown { result.append(.scopeUnknown) }
        if input.sampleGapCount > 0 { result.append(.incompleteSamples) }
        if input.scope == .dorm && !input.providerFresh { result.append(.providerUnknown) }
        return result.isEmpty ? [.observing] : result
    }
}

public enum ConnectionAdvice: Equatable, Sendable {
    public enum DNS: Sendable { case unmeasured, replied, unsuccessful }

    case disconnected, paused, running, weakSignal, dnsFailedWithEchoReply
    case echoMissingWithDNSReply, probesInconclusive, highLatency, probesResponded

    public var message: String {
        switch self {
        case .disconnected: return "開啟 macOS 網路設定，確認 Wi-Fi 已加入，或檢查有線接頭與轉接器。連上後再測一次。"
        case .paused: return "目前已暫停額外探測。恢復探測後可重試。"
        case .running: return "正在測試 ICMP 與 DNS。"
        case .weakSignal: return "預設 Wi-Fi 介面的訊號偏弱。移近基地台或改用有線連線，再比較結果。"
        case .dnsFailedWithEchoReply: return "ICMP 有回覆，但範例網域的 DNS 測試未成功。先確認是否需要登入網路，再檢查目前網路的 DNS 設定。"
        case .echoMissingWithDNSReply: return "DNS 有回應，但 ICMP 有封包未回覆。目標可能限制 ICMP，請用實際出問題的網站再確認。"
        case .probesInconclusive: return "目前的結果不足以定位原因。請測試其他網站，若多個網站均無法開啟，請檢查網路登入頁或重新連線。"
        case .highLatency: return "本次 ICMP 延遲偏高。可先暫停正在進行的大型傳輸，再重測並比較結果。"
        case .probesResponded: return "本次 ICMP 與 DNS 探測都有回應。若只有特定網站或 App 仍慢，請先比較其他網站或 App。"
        }
    }

    public static func evaluate(connected: Bool, probesAllowed: Bool, running: Bool,
                                defaultWiFiRSSI: Int?, echoLoss: Double?, latency: Double?,
                                dns: DNS) -> Self {
        if !connected { return .disconnected }
        if !probesAllowed { return .paused }
        if running { return .running }
        if let defaultWiFiRSSI, defaultWiFiRSSI <= -75 { return .weakSignal }
        if dns == .unsuccessful, let echoLoss, echoLoss < 1 { return .dnsFailedWithEchoReply }
        if dns == .replied, let echoLoss, echoLoss > 0 { return .echoMissingWithDNSReply }
        if let latency, latency >= 150 { return .highLatency }
        if dns == .replied, echoLoss == 0 { return .probesResponded }
        return .probesInconclusive
    }
}
