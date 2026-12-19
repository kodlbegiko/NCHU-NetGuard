import Foundation

/// Only contiguous, measured intervals form a valid baseline. A real idle interval is 0.
public struct MeasuredThroughputHistory: Sendable {
    public private(set) var samples: [ThroughputSample] = []
    private static let maxGapSeconds = 12.0
    private static let windowSeconds = 60.0
    private static let maxSamples = 30

    public init() {}

    public mutating func record(_ rate: Double?, at timestamp: Date) {
        guard let rate, rate.isFinite, rate >= 0, timestamp.timeIntervalSinceReferenceDate.isFinite else {
            removeAll()
            return
        }
        if let previous = samples.last {
            let elapsed = timestamp.timeIntervalSince(previous.timestamp)
            if !elapsed.isFinite || elapsed <= 0 || elapsed > Self.maxGapSeconds { removeAll() }
        }
        samples.append(ThroughputSample(timestamp: timestamp, bytesPerSecond: rate))
        samples.removeAll { timestamp.timeIntervalSince($0.timestamp) > Self.windowSeconds }
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
    }

    public mutating func removeAll() {
        samples.removeAll(keepingCapacity: true)
    }
}
