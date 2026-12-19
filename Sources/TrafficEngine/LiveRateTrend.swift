public struct LiveTransferRate: Equatable, Sendable {
    public let rxBytesPerSecond: Double
    public let txBytesPerSecond: Double

    public init(rxBytesPerSecond: Double, txBytesPerSecond: Double) {
        self.rxBytesPerSecond = rxBytesPerSecond
        self.txBytesPerSecond = txBytesPerSecond
    }
}

public struct LiveRateSnapshot: Equatable, Sendable {
    public let physical: LiveTransferRate?
    public let byInterface: [String: LiveTransferRate]

    public init(physical: LiveTransferRate? = nil, byInterface: [String: LiveTransferRate] = [:]) {
        self.physical = physical
        self.byInterface = byInterface
    }
}

/// A bounded window in monotonic seconds; missing observations divide the drawable line runs.
public struct LiveRateTrend: Sendable {
    public struct Point: Identifiable, Equatable, Sendable {
        public var id: Double { secondsFromLatest }
        public let secondsFromLatest: Double
        public let segment: UInt64
        public let rate: LiveTransferRate
    }

    private struct Tick: Sendable {
        let uptime: Double
        let rate: LiveTransferRate?
        let segment: UInt64
    }

    public static let windowSeconds = 60.0
    private static let capacity = 120
    private var ticks: [Tick] = []
    private var segment: UInt64 = 0

    public init() {}

    public var latestRate: LiveTransferRate? { ticks.last?.rate }

    public mutating func record(_ rate: LiveTransferRate?, uptime: Double) {
        guard uptime.isFinite else { return }
        if let latest = ticks.last {
            if uptime < latest.uptime {
                ticks.removeAll(keepingCapacity: true)
            } else if uptime == latest.uptime {
                ticks.removeLast()
            }
        }
        // A prolonged absence between measured observations also breaks the line.
        if ticks.last?.rate == nil || (ticks.last.map { uptime - $0.uptime > 30 } ?? false) {
            segment &+= 1
        }
        ticks.append(Tick(uptime: uptime, rate: rate, segment: segment))
        ticks.removeAll { uptime - $0.uptime > Self.windowSeconds }
        if ticks.count > Self.capacity { ticks.removeFirst(ticks.count - Self.capacity) }
    }

    public var recordedPoints: [Point] {
        guard let latest = ticks.last else { return [] }
        return ticks.compactMap { tick in
            tick.rate.map { Point(secondsFromLatest: tick.uptime - latest.uptime, segment: tick.segment, rate: $0) }
        }
    }

    /// Preserves a missing poll as an empty slot in the lightweight menu bar graphic.
    public func recentRates(limit: Int) -> [LiveTransferRate?] {
        ticks.suffix(max(0, limit)).map(\.rate)
    }
}
